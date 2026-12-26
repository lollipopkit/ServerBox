use crate::{core::config::{Config, MonitoringRule}, monitoring::SystemMetrics, utils::error::Result, monitoring::velocity::VelocityManager};
use crate::monitoring::plugin_rules;
use crate::monitoring::threshold::{Threshold, ThresholdType};
use sbm_app_runtime::metrics::{MetricStore, now_ms};
use tracing::{info, warn};

/// A rule over its threshold at a check: the rule as configured and the
/// reading that crossed it. `/alerts` answers these (`api::desk::DeskHub`);
/// `message` is the line every push channel got.
#[derive(Debug, Clone, PartialEq, serde::Serialize)]
pub struct Firing {
    pub rule: String,
    /// The rule's `monitor_type` as configured (`cpu`, `mem`, …).
    pub monitor_type: String,
    pub matcher: String,
    pub threshold: String,
    /// The reading, formatted as the rule compares it (`93.20%`).
    pub value: String,
    #[serde(skip)]
    pub message: String,
}

impl Firing {
    /// Whether [other] is the same configured rule at another check. By all of
    /// it: names are the operator's, and may be empty or given twice.
    pub fn is_of(&self, other: &Self) -> bool {
        self.key() == other.key()
    }

    pub fn key(&self) -> (&str, &str, &str, &str) {
        (&self.rule, &self.monitor_type, &self.matcher, &self.threshold)
    }
}

/// Checks every rule and answers the rules firing now: the monitoring loop
/// pushes them, and they make the desk's notifications and `/alerts`
/// (`api::desk`).
pub async fn check_rules_with_velocity(
    metrics: &SystemMetrics,
    config: &Config,
    velocity_manager: &VelocityManager,
    published: &MetricStore,
) -> Result<Vec<Firing>> {
    let mut firing = Vec::new();
    for rule in &config.get_monitoring().rules {
        match check_enhanced_rule(rule, metrics, velocity_manager, published).await {
            Ok(Some(fired)) => firing.push(fired),
            Ok(None) => {}
            Err(e) => warn!("Failed to check enhanced rule '{}': {}", rule.name, e),
        }
    }
    Ok(firing)
}

/// What a rule's `monitor_type` names.
///
/// Its own type rather than arms inside the dispatch below, because the set of
/// spellings is the thing worth testing and an `async` dispatch reports
/// nothing about which arm it took — an unrecognised one is a `warn!` and a
/// rule that never fires again.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RuleKind {
    Cpu,
    Memory,
    Swap,
    Disk,
    Network,
    Temperature,
    /// A metric an installed app publishes, named by the matcher.
    Plugin,
}

impl RuleKind {
    /// `None` when nothing here evaluates that type.
    ///
    /// The short spellings are the Go agent's, and are what its `config.json`
    /// holds. `Config::legacy` carries a rule's `type` across verbatim, so a
    /// migrated install arrives with `mem` and `net`, and every rule using one
    /// silently never fired — a line in the log and nothing else, for as long
    /// as the agent had been running. Accepted here rather than rewritten
    /// during migration: an install that already migrated is past that point,
    /// and repairing it would mean editing a config file the user owns.
    /// `temp` was always here, for the same reason.
    pub fn parse(monitor_type: &str) -> Option<Self> {
        match monitor_type {
            "cpu" => Some(Self::Cpu),
            "memory" | "mem" => Some(Self::Memory),
            "swap" => Some(Self::Swap),
            "disk" => Some(Self::Disk),
            "network" | "net" => Some(Self::Network),
            "temperature" | "temp" => Some(Self::Temperature),
            "plugin" => Some(Self::Plugin),
            _ => None,
        }
    }

    /// The kinds of threshold a reading of this type is compared with.
    fn thresholds(self) -> &'static [ThresholdType] {
        match self {
            Self::Cpu | Self::Memory | Self::Swap | Self::Disk => PERCENT,
            Self::Temperature => TEMPERATURE,
            Self::Network => SPEED,
            Self::Plugin => ANY,
        }
    }
}

const PERCENT: &[ThresholdType] = &[ThresholdType::Percent];
const TEMPERATURE: &[ThresholdType] = &[ThresholdType::Temperature];
const SPEED: &[ThresholdType] = &[ThresholdType::Speed, ThresholdType::Size];
const ANY: &[ThresholdType] =
    &[ThresholdType::Percent, ThresholdType::Size, ThresholdType::Speed, ThresholdType::Temperature, ThresholdType::Number];

/// What a memory or swap rule compares, by its matcher: blank is the share in
/// use.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum MemoryPart {
    Used,
    Free,
    /// What the kernel could still hand out, which for swap is what is free.
    Available,
}

impl MemoryPart {
    fn parse(kind: RuleKind, matcher: &str) -> Option<Self> {
        match (kind, matcher) {
            (_, "" | "used") | (RuleKind::Memory, "memory") | (RuleKind::Swap, "swap") => Some(Self::Used),
            (_, "free") => Some(Self::Free),
            (_, "avail") => Some(Self::Available),
            _ => None,
        }
    }
}

/// Which core a CPU rule compares: `None` is all of them together, by `cpu` or
/// blank.
fn cpu_core(matcher: &str) -> std::result::Result<Option<usize>, String> {
    match matcher {
        "" | "cpu" => Ok(None),
        _ => matcher
            .strip_prefix("cpu")
            .and_then(|core| core.parse().ok())
            .map(Some)
            .ok_or_else(|| format!("Invalid CPU matcher: {matcher}")),
    }
}

fn memory_part(kind: RuleKind, matcher: &str) -> std::result::Result<MemoryPart, String> {
    let label = match kind {
        RuleKind::Swap => "swap",
        _ => "memory",
    };
    MemoryPart::parse(kind, matcher).ok_or_else(|| format!("Invalid {label} matcher: {matcher}"))
}

/// Whether the check below can compare [rule]: a threshold it reads, in a unit
/// its metric is measured in, and a matcher that names one of its readings. A
/// rule that fails this never fires.
pub fn validate(rule: &MonitoringRule) -> std::result::Result<(), String> {
    let kind = RuleKind::parse(&rule.monitor_type).ok_or_else(|| format!("Unknown monitor type: {}", rule.monitor_type))?;
    // A plugin's is compared with a state or a plain number too.
    if kind != RuleKind::Plugin {
        let threshold = Threshold::parse(&rule.threshold).map_err(|_| format!("Invalid threshold format: {}", rule.threshold))?;
        if !kind.thresholds().contains(&threshold.threshold_type) {
            return Err(format!("Threshold {} has a unit {} is not measured in", rule.threshold, rule.monitor_type));
        }
    }
    match kind {
        RuleKind::Cpu => cpu_core(&rule.matcher).map(drop),
        RuleKind::Memory | RuleKind::Swap => memory_part(kind, &rule.matcher).map(drop),
        // Anything but a direction is both of them together.
        RuleKind::Network | RuleKind::Disk | RuleKind::Temperature => Ok(()),
        RuleKind::Plugin => plugin_rules::validate(rule),
    }
}

async fn check_enhanced_rule(
    rule: &MonitoringRule, 
    metrics: &SystemMetrics, 
    velocity_manager: &VelocityManager,
    published: &MetricStore,
) -> Result<Option<Firing>> {
    let Some(kind) = RuleKind::parse(&rule.monitor_type) else {
        warn!("Unknown monitor type: {}", rule.monitor_type);
        return Ok(None);
    };

    let (should_alert, _current_value, formatted_value) = match kind {
        RuleKind::Cpu => check_cpu_rule(rule, metrics).await?,
        RuleKind::Memory => check_memory_rule(rule, metrics).await?,
        RuleKind::Swap => check_swap_rule(rule, metrics).await?,
        RuleKind::Disk => check_disk_rule(rule, metrics).await?,
        RuleKind::Network => check_network_rule(rule, metrics, velocity_manager).await?,
        RuleKind::Temperature => check_temperature_rule(rule, metrics).await?,
        RuleKind::Plugin => plugin_rules::check(rule, published, now_ms()),
    };

    if should_alert {
        let message = format!(
            "Alert: {} - {} {} (threshold: {})",
            rule.name,
            // A blank one is the whole of what the type names.
            if rule.matcher.is_empty() { &rule.monitor_type } else { &rule.matcher },
            formatted_value,
            rule.threshold
        );
        
        info!("Triggering enhanced alert: {}", message);
        return Ok(Some(Firing {
            rule: rule.name.clone(),
            monitor_type: rule.monitor_type.clone(),
            matcher: rule.matcher.clone(),
            threshold: rule.threshold.clone(),
            value: formatted_value,
            message,
        }));
    }

    Ok(None)
}


/// Evaluates [threshold] against [value] only when its unit applies to [kind].
fn should_trigger(kind: RuleKind, threshold: &str, value: f64) -> Result<bool> {
    match Threshold::parse(threshold) {
        Ok(t) if kind.thresholds().contains(&t.threshold_type) => Ok(t.is_true(value)),
        Ok(t) => {
            warn!("Threshold type {:?} not applicable for {:?}: {}", t.threshold_type, kind, threshold);
            Ok(false)
        }
        Err(_) => {
            warn!("Invalid threshold format: {}", threshold);
            Ok(false)
        }
    }
}

async fn check_cpu_rule(rule: &MonitoringRule, metrics: &SystemMetrics) -> Result<(bool, f64, String)> {
    let usage = match cpu_core(&rule.matcher) {
        Ok(None) => metrics.cpu_usage as f64,
        Ok(Some(index)) => {
            let Some(core) = metrics.cpu_cores.get(index) else {
                warn!("CPU core {} not found", index);
                return Ok((false, 0.0, "0.00%".to_string()));
            };
            // adapt_cpu already resolved this per platform; deriving it from
            // used/total here would be the since-boot average on Linux
            let Some(usage) = core.usage_percent else {
                // No baseline yet (first Linux cycle) — no reading to judge
                return Ok((false, 0.0, "--".to_string()));
            };
            usage as f64
        }
        Err(e) => {
            warn!("{e}");
            return Ok((false, 0.0, "0.00%".to_string()));
        }
    };
    let should_alert = should_trigger(RuleKind::Cpu, &rule.threshold, usage)?;
    Ok((should_alert, usage, format!("{usage:.2}%")))
}

async fn check_memory_rule(rule: &MonitoringRule, metrics: &SystemMetrics) -> Result<(bool, f64, String)> {
    // `adapt_memory` reports an absent sample as zeros, so a total of 0 means
    // /proc/meminfo (or its platform equivalent) could not be read — no machine
    // has no memory. Judged as a reading it is 0% used, which silences a "high
    // memory" rule, and `avail` divides by it: NaN compares false against every
    // threshold, so that rule can never fire again.
    if metrics.memory.total == 0 {
        warn!("No memory reading this cycle; skipping rule '{}'", rule.name);
        return Ok((false, 0.0, "--".to_string()));
    }

    let value = match memory_part(RuleKind::Memory, &rule.matcher) {
        Ok(MemoryPart::Used) => metrics.memory.usage_percent as f64,
        Ok(MemoryPart::Free) => 100.0 - metrics.memory.usage_percent as f64,
        Ok(MemoryPart::Available) => metrics.memory.free as f64 / metrics.memory.total as f64 * 100.0,
        Err(e) => {
            warn!("{e}");
            return Ok((false, 0.0, "0.00%".to_string()));
        }
    };
    let should_alert = should_trigger(RuleKind::Memory, &rule.threshold, value)?;
    Ok((should_alert, value, format!("{value:.2}%")))
}

async fn check_swap_rule(rule: &MonitoringRule, metrics: &SystemMetrics) -> Result<(bool, f64, String)> {
    let value = match memory_part(RuleKind::Swap, &rule.matcher) {
        Ok(MemoryPart::Used) => metrics.swap.usage_percent as f64,
        Ok(MemoryPart::Free | MemoryPart::Available) => 100.0 - metrics.swap.usage_percent as f64,
        Err(e) => {
            warn!("{e}");
            return Ok((false, 0.0, "0.00%".to_string()));
        }
    };
    let should_alert = should_trigger(RuleKind::Swap, &rule.threshold, value)?;
    Ok((should_alert, value, format!("{value:.2}%")))
}

async fn check_disk_rule(rule: &MonitoringRule, metrics: &SystemMetrics) -> Result<(bool, f64, String)> {
    // Disk usage comes from `df`, which the native sampler abandons on a
    // timeout (an unresponsive network mount) and reports as no filesystems at
    // all. That aggregates to a total of 0 and a usage of 0%, which reads as a
    // measured "empty disk": a `<10%` rule fires on a machine that is fine, and
    // a `>=90%` rule stays quiet on one that is filling up.
    if metrics.disk.total == 0 {
        warn!("No disk reading this cycle; skipping rule '{}'", rule.name);
        return Ok((false, 0.0, "--".to_string()));
    }

    let usage = metrics.disk.usage_percent as f64;
    let should_alert = should_trigger(RuleKind::Disk, &rule.threshold, usage)?;
    let formatted = format!("{:.2}%", usage);
    Ok((should_alert, usage, formatted))
}

async fn check_network_rule(
    rule: &MonitoringRule,
    metrics: &SystemMetrics,
    velocity_manager: &VelocityManager
) -> Result<(bool, f64, String)> {
    let matcher = &rule.matcher;
    if let Ok(velocity_metrics) = velocity_manager.get_server_velocity(&metrics.server_name).await {
        // A speed is the difference between two samples, so there is none until
        // the second one lands: after an agent restart, after a gap in
        // collection, and for an interface that has just appeared. `None` is
        // that state and is not 0 B/s — a bare threshold parses as `<`
        // (`Threshold::parse`, Go-compatible), so substituting zero reports the
        // link as down every time the agent starts.
        let Some(value) = (match matcher.as_str() {
            "rx" | "in" => velocity_metrics.network_rx_speed,
            "tx" | "out" => velocity_metrics.network_tx_speed,
            _ => match (velocity_metrics.network_rx_speed, velocity_metrics.network_tx_speed) {
                (Some(rx), Some(tx)) => Some(rx + tx),
                _ => None,
            },
        }) else {
            return Ok((false, 0.0, "--".to_string()));
        };

        let should_alert = should_trigger(RuleKind::Network, &rule.threshold, value)?;
        let formatted = format_network_speed(value);

        Ok((should_alert, value, formatted))
    } else {
        Ok((false, 0.0, "--".to_string()))
    }
}

async fn check_temperature_rule(rule: &MonitoringRule, metrics: &SystemMetrics) -> Result<(bool, f64, String)> {
    if let Some(temp) = metrics.temperature {
        let temp_value = temp as f64;
        let should_alert = should_trigger(RuleKind::Temperature, &rule.threshold, temp_value)?;
        let formatted = format!("{:.1}°C", temp_value);
        Ok((should_alert, temp_value, formatted))
    } else {
        Ok((false, 0.0, "N/A".to_string()))
    }
}

fn format_network_speed(bytes_per_sec: f64) -> String {
    const KB: f64 = 1024.0;
    const MB: f64 = 1024.0 * 1024.0;
    const GB: f64 = 1024.0 * 1024.0 * 1024.0;

    if bytes_per_sec >= GB {
        format!("{:.2} GB/s", bytes_per_sec / GB)
    } else if bytes_per_sec >= MB {
        format!("{:.2} MB/s", bytes_per_sec / MB)
    } else if bytes_per_sec >= KB {
        format!("{:.2} KB/s", bytes_per_sec / KB)
    } else {
        format!("{:.2} B/s", bytes_per_sec)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::core::config::Config;
    use crate::monitoring::SystemMetrics;
    use chrono::Utc;

    #[tokio::test]
    async fn test_threshold_parsing() {
        // Test various threshold formats
        assert!(should_trigger(RuleKind::Cpu, ">=77%", 80.0).unwrap());
        assert!(!should_trigger(RuleKind::Cpu, ">=77%", 70.0).unwrap());
        assert!(!should_trigger(RuleKind::Cpu, ">=70c", 80.0).unwrap());
        assert!(should_trigger(RuleKind::Temperature, ">=70c", 80.0).unwrap());
        assert!(!should_trigger(RuleKind::Temperature, ">=80%", 90.0).unwrap());
        
        assert!(should_trigger(RuleKind::Cpu, ">77%", 78.0).unwrap());
        assert!(!should_trigger(RuleKind::Cpu, ">77%", 77.0).unwrap());
        
        assert!(should_trigger(RuleKind::Cpu, "<=10%", 5.0).unwrap());
        assert!(!should_trigger(RuleKind::Cpu, "<=10%", 15.0).unwrap());
        
        assert!(should_trigger(RuleKind::Cpu, "<10%", 9.0).unwrap());
        assert!(!should_trigger(RuleKind::Cpu, "<10%", 10.0).unwrap());
    }

    #[tokio::test]
    async fn test_rule_evaluation() {
        let config = Config::default();
        
        let _metrics = SystemMetrics {
            timestamp: Utc::now(),
            extended_updated_at: Utc::now(),
            server_name: "test".to_string(),
            cpu_usage: 85.0, // Should trigger CPU alert (>=77%)
            cpu_cores: vec![crate::monitoring::timeseries::CpuCoreTime {
                used: 85,
                total: 100,
                usage_percent: Some(85.0),
            }],
            memory: crate::monitoring::MemoryMetrics {
                total: 1000,
                used: 800,
                free: 200,
                usage_percent: 80.0, // Should not trigger memory alert (>=85%)
            },
            swap: crate::monitoring::SwapMetrics {
                total: 500,
                used: 100,
                usage_percent: 20.0,
            },
            disk: crate::monitoring::DiskMetrics {
                total: 10000,
                used: 9500,
                free: 500,
                usage_percent: 95.0, // Should trigger disk alert (>=90%)
            },
            network: crate::monitoring::NetworkMetrics {
                rx_bytes: 1000,
                tx_bytes: 2000,
            },
            temperature: Some(65.0),
            temps: vec![],
            sys: None,
            os_id: None,
            os_id_like: Vec::new(),
            cpu_brand: None,
            disk_details: vec![],
            block_devices: vec![],
            swap_areas: vec![],
            ifaces: vec![],
            uptime: None,
            conn: None,
            diskio: vec![],
            diskio_rate: vec![],
            ips: vec![],
            load_avg: None,
            cpu_freq_mhz: None,
            kernel: None,
            arch: None,
            top_procs: vec![],
            tcp_states: vec![],
            iface_addrs: vec![],
            iface_speeds: vec![],
            custom_cmds: vec![],
        };

        // This test would need velocity_manager to work with check_rules_with_velocity
        // For now we just test that the function exists and rules are parsed correctly
        assert!(!config.get_monitoring().rules.is_empty());
    }

    fn rule(monitor_type: &str, matcher: &str, threshold: &str) -> MonitoringRule {
        MonitoringRule {
            name: format!("{monitor_type}-{matcher}"),
            monitor_type: monitor_type.to_string(),
            threshold: threshold.to_string(),
            matcher: matcher.to_string(),
        }
    }

    /// Every field zeroed, which is what `adapt_memory`/`aggregate_disks`
    /// produce when the sample behind them is missing.
    fn empty_metrics() -> SystemMetrics {
        SystemMetrics {
            timestamp: Utc::now(),
            extended_updated_at: Utc::now(),
            server_name: "test".to_string(),
            cpu_usage: 0.0,
            cpu_cores: vec![],
            memory: crate::monitoring::MemoryMetrics {
                total: 0,
                used: 0,
                free: 0,
                usage_percent: 0.0,
            },
            swap: crate::monitoring::SwapMetrics {
                total: 0,
                used: 0,
                usage_percent: 0.0,
            },
            disk: crate::monitoring::DiskMetrics {
                total: 0,
                used: 0,
                free: 0,
                usage_percent: 0.0,
            },
            network: crate::monitoring::NetworkMetrics {
                rx_bytes: 0,
                tx_bytes: 0,
            },
            temperature: None,
            temps: vec![],
            sys: None,
            os_id: None,
            os_id_like: Vec::new(),
            cpu_brand: None,
            disk_details: vec![],
            block_devices: vec![],
            swap_areas: vec![],
            ifaces: vec![],
            uptime: None,
            conn: None,
            diskio: vec![],
            diskio_rate: vec![],
            ips: vec![],
            load_avg: None,
            cpu_freq_mhz: None,
            kernel: None,
            arch: None,
            top_procs: vec![],
            tcp_states: vec![],
            iface_addrs: vec![],
            iface_speeds: vec![],
            custom_cmds: vec![],
        }
    }

    /// `/proc/meminfo` unreadable arrives as a total of 0. `avail` divided by
    /// it, so the rule compared NaN — false against every threshold — and the
    /// low-memory alert could never fire again.
    #[tokio::test]
    async fn memory_rule_skips_a_cycle_with_no_reading() {
        let metrics = empty_metrics();

        let (alert, value, formatted) = check_memory_rule(&rule("memory", "avail", "<=10%"), &metrics)
            .await
            .unwrap();
        assert!(!alert);
        assert!(!value.is_nan(), "a missing sample must not produce NaN");
        assert_eq!(formatted, "--");

        // The same total of 0 reads as 0% used, which would silence this one.
        let (alert, _, formatted) = check_memory_rule(&rule("memory", "used", ">=90%"), &metrics)
            .await
            .unwrap();
        assert!(!alert);
        assert_eq!(formatted, "--");
    }

    #[tokio::test]
    async fn memory_rule_fires_on_a_real_reading() {
        let mut metrics = empty_metrics();
        metrics.memory = crate::monitoring::MemoryMetrics {
            total: 1000,
            used: 950,
            free: 50,
            usage_percent: 95.0,
        };

        let (alert, _, _) = check_memory_rule(&rule("memory", "used", ">=90%"), &metrics)
            .await
            .unwrap();
        assert!(alert);

        let (alert, value, _) = check_memory_rule(&rule("memory", "avail", "<=10%"), &metrics)
            .await
            .unwrap();
        assert!(alert);
        assert_eq!(value, 5.0);
    }

    /// A `df` that timed out leaves no filesystems, which aggregates to a total
    /// of 0 and 0% used — indistinguishable from a measured empty disk.
    #[tokio::test]
    async fn disk_rule_skips_a_cycle_with_no_reading() {
        let (alert, _, formatted) = check_disk_rule(&rule("disk", "", "<10%"), &empty_metrics())
            .await
            .unwrap();
        assert!(!alert, "an absent reading must not fire a low-usage rule");
        assert_eq!(formatted, "--");
    }

    #[tokio::test]
    async fn disk_rule_fires_on_a_real_reading() {
        let mut metrics = empty_metrics();
        metrics.disk = crate::monitoring::DiskMetrics {
            total: 10000,
            used: 9500,
            free: 500,
            usage_percent: 95.0,
        };

        let (alert, _, _) = check_disk_rule(&rule("disk", "", ">=90%"), &metrics)
            .await
            .unwrap();
        assert!(alert);
    }

    /// A speed needs two samples. Until the second one lands there is no
    /// reading, and substituting 0 B/s made every agent restart report the
    /// link as down: a bare threshold parses as `<`.
    #[tokio::test]
    async fn network_rule_skips_a_cycle_with_no_speed_yet() {
        let velocity = VelocityManager::new();
        let metrics = empty_metrics();

        for matcher in ["rx", "tx", ""] {
            let (alert, value, formatted) =
                check_network_rule(&rule("network", matcher, "1m/s"), &metrics, &velocity)
                    .await
                    .unwrap();
            assert!(!alert, "matcher {matcher:?} fired without a reading");
            assert_eq!(value, 0.0);
            assert_eq!(formatted, "--");
        }
    }

    #[tokio::test]
    async fn network_rule_fires_once_a_speed_is_measured() {
        let mut velocity = VelocityManager::new();
        let now = Utc::now();
        velocity
            .update_server_metrics("test", 0, 0, vec![], now - chrono::Duration::seconds(10))
            .await;
        velocity
            .update_server_metrics("test", 10_000_000, 10_000_000, vec![], now)
            .await;

        // 10 MB over 10 s, against a threshold in KiB/s.
        let (alert, value, _) = check_network_rule(
            &rule("network", "rx", ">100k/s"),
            &empty_metrics(),
            &velocity,
        )
        .await
        .unwrap();
        assert!(alert, "expected a measured speed, got {value}");
    }

    #[test]
    fn test_invalid_threshold_format() {
        // Test invalid threshold formats
        assert!(!should_trigger(RuleKind::Cpu, "invalid", 50.0).unwrap());
        assert!(!should_trigger(RuleKind::Cpu, "", 50.0).unwrap());
        assert!(!should_trigger(RuleKind::Cpu, "50", 60.0).unwrap()); // Missing operator
    }

    /// The spellings a migrated Go `config.json` arrives with. Each one that
    /// stops being recognised is a rule that goes on sitting in the config,
    /// looking configured, and never firing again.
    #[test]
    fn the_go_agent_spellings_still_name_a_check() {
        for (spelling, expected) in [
            ("cpu", RuleKind::Cpu),
            ("mem", RuleKind::Memory),
            ("memory", RuleKind::Memory),
            ("swap", RuleKind::Swap),
            ("disk", RuleKind::Disk),
            ("net", RuleKind::Network),
            ("network", RuleKind::Network),
            ("temp", RuleKind::Temperature),
            ("temperature", RuleKind::Temperature),
        ] {
            assert_eq!(
                RuleKind::parse(spelling),
                Some(expected),
                "'{spelling}' should evaluate as {expected:?}",
            );
        }
    }

    #[test]
    fn a_rule_that_could_never_fire_is_refused() {
        for (kind, matcher, threshold) in [
            ("cpu", "", ">=80%"),
            ("cpu", "cpu", ">=80%"),
            ("cpu", "cpu12", ">=80%"),
            ("memory", "", ">=80%"),
            ("mem", "avail", "<10%"),
            ("swap", "avail", "<10%"),
            ("swap", "swap", ">=80%"),
            // What the app and the panel offer for these two.
            ("network", "", ">=10m/s"),
            ("temperature", "", ">=70c"),
            ("disk", "whatever it says", ">=90%"),
        ] {
            assert_eq!(validate(&rule(kind, matcher, threshold)), Ok(()), "{kind} {matcher}");
        }
        for (kind, matcher, threshold) in [
            // What a new rule used to be left with once its type was changed.
            ("memory", "cpu", ">=80%"),
            ("swap", "cpu", ">=80%"),
            ("swap", "memory", ">=80%"),
            ("cpu", "used", ">=80%"),
            ("cpu", "cpux", ">=80%"),
            ("cpu", "", ">10m/s"),
            ("cpu", "", ">=70c"),
            ("disk", "", ">=85c"),
            ("temperature", "", ">=80%"),
            ("nonsense", "", ">=80%"),
        ] {
            assert!(validate(&rule(kind, matcher, threshold)).is_err(), "{kind} {matcher} {threshold}");
        }
        let swap_err = validate(&rule("swap", "cpu", ">=80%")).unwrap_err();
        assert!(swap_err.contains("swap"), "{swap_err}");
    }

    #[test]
    fn a_type_nothing_evaluates_is_refused_rather_than_guessed() {
        assert_eq!(RuleKind::parse("nonsense"), None);
        // Neither a prefix nor a case variation: guessing here would attach a
        // rule to a metric its author did not name.
        assert_eq!(RuleKind::parse("Memory"), None);
        assert_eq!(RuleKind::parse("netw"), None);
    }
}
