//! Metrics a plugin is told of when they change (`watchMetrics` in
//! `manifest.json`, `hook-event.metrics-changed`): its own notice of what the
//! host and other plugins publish, instead of a probe that reads it again.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::time::{Duration, Instant};

use crate::metrics::{MetricSample, MetricValue, valid_metric_key};

/// The permission that lets a plugin read the metrics it does not publish.
pub const WATCH_PERMISSION: &str = "status";

/// Between two notices to one plugin about one server.
pub const WATCH_MIN_INTERVAL: Duration = Duration::from_secs(10);

const MAX_PATTERNS: usize = 16;
/// Keys in one notice; the rest are in the next.
const MAX_KEYS: usize = 64;

/// Checks the patterns a manifest with [permissions] declares: a key, or the
/// start of some followed by `.*`.
pub fn validate_watch(patterns: &[String], permissions: &[String]) -> Result<(), String> {
    if patterns.is_empty() {
        return Ok(());
    }
    if patterns.len() > MAX_PATTERNS {
        return Err(format!("watchMetrics: more than {MAX_PATTERNS}"));
    }
    for pattern in patterns {
        let key = pattern.strip_suffix(".*").unwrap_or(pattern);
        let named = key == "core" || key.starts_with("core.") || key.starts_with("plugin.");
        if !named || !valid_metric_key(key) {
            return Err(format!("watchMetrics: invalid `{pattern}`"));
        }
    }
    if !permissions.iter().any(|p| p == WATCH_PERMISSION) {
        return Err(format!("watchMetrics needs the `{WATCH_PERMISSION}` permission"));
    }
    Ok(())
}

/// Whether [key] is one [pattern] asks for.
pub fn matches(pattern: &str, key: &str) -> bool {
    match pattern.strip_suffix(".*") {
        Some(prefix) => key.strip_prefix(prefix).is_some_and(|rest| rest.starts_with('.')),
        None => pattern == key,
    }
}

type Labels = Vec<(String, String)>;

/// What one plugin was last told of one server.
#[derive(Default)]
struct Told {
    at: Option<Instant>,
    values: BTreeMap<(String, Labels), MetricValue>,
}

/// Every plugin's, by plugin and server.
#[derive(Default)]
pub(crate) struct Watches(HashMap<(String, String), Told>);

impl Watches {
    /// The keys of [samples] with another value than [plugin] was last told of
    /// [target], or gone since; none sooner than [`WATCH_MIN_INTERVAL`].
    pub fn changed(&mut self, plugin: &str, target: &str, samples: Vec<MetricSample>, now: Instant) -> Vec<String> {
        let told = self.0.entry((plugin.to_string(), target.to_string())).or_default();
        if told.at.is_some_and(|at| now.saturating_duration_since(at) < WATCH_MIN_INTERVAL) {
            return Vec::new();
        }
        let now_values: BTreeMap<_, _> = samples.into_iter().map(|s| ((s.key, s.labels), s.value)).collect();
        let differs = now_values.iter().filter(|(id, value)| told.values.get(id) != Some(value)).map(|(id, _)| &id.0);
        let gone = told.values.keys().filter(|id| !now_values.contains_key(id)).map(|id| &id.0);
        let keys: BTreeSet<String> = differs.chain(gone).take(MAX_KEYS).cloned().collect();
        if keys.is_empty() {
            return Vec::new();
        }
        told.at = Some(now);
        // Only what is told of now counts as told.
        told.values.retain(|id, _| !keys.contains(&id.0) || now_values.contains_key(id));
        told.values.extend(now_values.into_iter().filter(|(id, _)| keys.contains(&id.0)));
        keys.into_iter().collect()
    }

    pub fn forget_plugin(&mut self, plugin: &str) {
        self.0.retain(|(id, _), _| id != plugin);
    }

    pub fn forget_target(&mut self, target: &str) {
        self.0.retain(|(_, id), _| id != target);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(key: &str, disk: Option<&str>, value: f64) -> MetricSample {
        let labels = disk.map(|d| ("disk".to_string(), d.to_string())).into_iter().collect();
        MetricSample { key: key.into(), labels, value: MetricValue::Gauge(value), ts_ms: 1, unit: None }
    }

    #[test]
    fn a_pattern_is_a_key_or_what_is_under_it() {
        let status = ["status".to_string()];
        let check = |pattern: &str| validate_watch(&[pattern.to_string()], &status);
        for ok in ["core.*", "core.cpu.usage", "plugin.acme.ups.*", "plugin.acme.ups.charge"] {
            assert_eq!(check(ok), Ok(()), "{ok}");
        }
        for wrong in ["*", "", "cpu", "core*", "core.*.usage", "other.key", "core..x"] {
            assert!(check(wrong).is_err(), "{wrong}");
        }
        assert_eq!(validate_watch(&[], &[]), Ok(()));
        assert!(validate_watch(&["core.*".into()], &["metrics".into()]).unwrap_err().contains("`status`"));
        assert!(validate_watch(&vec!["core.*".to_string(); 17], &status).is_err());

        assert!(matches("plugin.acme.ups.*", "plugin.acme.ups.charge"));
        assert!(!matches("plugin.acme.ups.*", "plugin.acme.upsilon.charge"));
        assert!(matches("core.cpu", "core.cpu") && !matches("core.cpu", "core.cpu.usage"));
    }

    #[test]
    fn a_plugin_is_told_what_differs_and_not_too_often() {
        let mut watches = Watches::default();
        let start = Instant::now();
        let mut at = |step: u32, samples: Vec<MetricSample>| watches.changed("a", "s", samples, start + WATCH_MIN_INTERVAL * step);
        assert_eq!(at(0, vec![sample("core.x", None, 1.0), sample("core.y", None, 1.0)]), ["core.x", "core.y"]);
        assert_eq!(at(1, vec![sample("core.x", None, 1.0), sample("core.y", None, 1.0)]), Vec::<String>::new());
        // One disk of several.
        assert_eq!(at(2, vec![sample("core.x", Some("a"), 1.0), sample("core.x", None, 1.0), sample("core.y", None, 1.0)]), ["core.x"]);
        assert_eq!(at(3, vec![sample("core.x", None, 2.0), sample("core.y", None, 1.0)]), ["core.x"]);
        // Gone.
        assert_eq!(at(4, vec![sample("core.x", None, 2.0)]), ["core.y"]);

        let soon = start + WATCH_MIN_INTERVAL * 4 + Duration::from_secs(1);
        assert!(watches.changed("a", "s", vec![sample("core.x", None, 3.0)], soon).is_empty());
        // Another plugin and another server have their own time.
        assert_eq!(watches.changed("b", "s", vec![sample("core.x", None, 3.0)], soon), ["core.x"]);
        assert_eq!(watches.changed("a", "t", vec![sample("core.x", None, 3.0)], soon), ["core.x"]);
        // Kept for the next.
        assert_eq!(watches.changed("a", "s", vec![sample("core.x", None, 3.0)], soon + WATCH_MIN_INTERVAL), ["core.x"]);
    }

    #[test]
    fn what_does_not_fit_in_a_notice_is_in_the_next() {
        let mut watches = Watches::default();
        let start = Instant::now();
        let samples = |n: usize| (0..n).map(|i| sample(&format!("core.k{i:03}"), None, 1.0)).collect::<Vec<_>>();
        assert_eq!(watches.changed("a", "s", samples(100), start).len(), MAX_KEYS);
        assert_eq!(watches.changed("a", "s", samples(100), start + WATCH_MIN_INTERVAL).len(), 100 - MAX_KEYS);
        assert!(watches.changed("a", "s", samples(100), start + WATCH_MIN_INTERVAL * 2).is_empty());
    }
}
