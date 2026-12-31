//! Metrics a plugin is told of when they change (`watchMetrics` in
//! `manifest.json`, `hook-event.metrics-changed`): its own notice of what the
//! host and other plugins publish, instead of a probe that reads it again.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::ops::Bound;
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
        let (key, wildcard) = match pattern.strip_suffix(".*") {
            Some(prefix) => (prefix, true),
            None => (pattern.as_str(), false),
        };
        if !valid_metric_key(key) {
            return Err(format!("watchMetrics: invalid `{pattern}`"));
        }
        let segments = key.split('.').count();
        let valid_scope = if key == "core" {
            // Bare `"core"` cannot match any published metric (`core.<name>`).
            wildcard
        } else if key.starts_with("core.") {
            true
        } else if key.starts_with("plugin.") {
            // Plugin metrics are `plugin.<pub>.<name>.<metric>`: a wildcard
            // needs at least `plugin.<pub>.<name>.*` (3 segments), an exact
            // key needs at least 4 segments.
            if wildcard { segments >= 3 } else { segments >= 4 }
        } else {
            false
        };
        if !valid_scope {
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
    /// Last emitted metric key name when a cycle had more than [`MAX_KEYS`]
    /// distinct changed/gone keys, so the next cycle rotates fairly past it.
    cursor: Option<String>,
}

/// Uncommitted metric-watch batch produced by [`Watches::peek_if_epoch`].
///
/// Only committed into [`Watches`] once the `metrics-changed` hook succeeds so
/// transient delivery failures or cancellations never drop steady-state changes.
pub struct PendingWatch {
    target: String,
    target_epoch: Option<u64>,
    keys: Vec<String>,
    snapshot: BTreeMap<(String, Labels), MetricValue>,
    next_cursor: Option<String>,
    now: Instant,
}

impl PendingWatch {
    pub fn target(&self) -> &str {
        &self.target
    }

    pub(crate) fn with_target_epoch(mut self, target_epoch: u64) -> Self {
        self.target_epoch = Some(target_epoch);
        self
    }

    pub(crate) fn target_epoch(&self) -> Option<u64> {
        self.target_epoch
    }

    pub fn keys(&self) -> &[String] {
        &self.keys
    }

    pub fn into_keys(self) -> Vec<String> {
        self.keys
    }
}

/// Every plugin's, by plugin and server, with monotonic epochs bumped on
/// `forget_*` so stale callers cannot re-insert cleared watch entries.
#[derive(Default)]
pub(crate) struct Watches {
    told: HashMap<(String, String), Told>,
    global_epoch: u64,
    plugin_epochs: HashMap<String, u64>,
}

impl Watches {
    /// Current watch-invalidation epoch for [plugin].
    pub fn epoch(&self, plugin: &str) -> u64 {
        self.global_epoch
            .wrapping_add(self.plugin_epochs.get(plugin).copied().unwrap_or(0))
    }

    /// Whether [plugin] is past [`WATCH_MIN_INTERVAL`] for [target] at [now].
    pub fn is_ready(&self, plugin: &str, target: &str, now: Instant) -> bool {
        let map_key = (plugin.to_string(), target.to_string());
        !self.told.get(&map_key).is_some_and(|existing| {
            existing.at.is_some_and(|at| now.saturating_duration_since(at) < WATCH_MIN_INTERVAL)
        })
    }

    /// Peeks up to [`MAX_KEYS`] changed or gone metric keys for [plugin] on
    /// [target] without mutating watch state; call [`Self::commit_if_epoch`]
    /// after hook delivery succeeds, or [`Self::note_attempt_if_epoch`] on
    /// failure to preserve changes while still respecting [`WATCH_MIN_INTERVAL`].
    pub fn peek_if_epoch(
        &self,
        plugin: &str,
        expected_epoch: Option<u64>,
        target: &str,
        samples: Vec<MetricSample>,
        now: Instant,
    ) -> Option<PendingWatch> {
        if expected_epoch.is_some_and(|exp| self.epoch(plugin) != exp) {
            return None;
        }
        let map_key = (plugin.to_string(), target.to_string());
        let existing = self.told.get(&map_key);
        if existing.is_some_and(|e| e.at.is_some_and(|at| now.saturating_duration_since(at) < WATCH_MIN_INTERVAL)) {
            return None;
        }
        let now_values: BTreeMap<_, _> = samples.into_iter().map(|s| ((s.key, s.labels), s.value)).collect();
        let existing_values = existing.map(|t| &t.values);
        let mut all_changed = BTreeSet::new();
        for (id, value) in &now_values {
            if existing_values.and_then(|v| v.get(id)) != Some(value) {
                all_changed.insert(id.0.clone());
            }
        }
        if let Some(values) = existing_values {
            for id in values.keys() {
                if !now_values.contains_key(id) {
                    all_changed.insert(id.0.clone());
                }
            }
        }
        if all_changed.is_empty() {
            return None;
        }
        let (keys, next_cursor) = if all_changed.len() <= MAX_KEYS {
            (all_changed.into_iter().collect::<Vec<_>>(), None)
        } else {
            let cursor = existing.and_then(|e| e.cursor.as_deref());
            let mut picked = Vec::with_capacity(MAX_KEYS);
            if let Some(after) = cursor {
                for key in all_changed.range::<str, _>((Bound::Excluded(after), Bound::Unbounded)) {
                    picked.push(key.clone());
                    if picked.len() >= MAX_KEYS {
                        break;
                    }
                }
                if picked.len() < MAX_KEYS {
                    for key in all_changed.range::<str, _>((Bound::Unbounded, Bound::Included(after))) {
                        picked.push(key.clone());
                        if picked.len() >= MAX_KEYS {
                            break;
                        }
                    }
                }
            } else {
                picked.extend(all_changed.into_iter().take(MAX_KEYS));
            }
            let next = picked.last().cloned();
            (picked, next)
        };
        let key_set: BTreeSet<&str> = keys.iter().map(String::as_str).collect();
        let snapshot = now_values
            .into_iter()
            .filter(|(id, _)| key_set.contains(id.0.as_str()))
            .collect();
        Some(PendingWatch {
            target: target.to_string(),
            target_epoch: None,
            keys,
            snapshot,
            next_cursor,
            now,
        })
    }

    /// Commits a previously peeked watch batch after successful delivery.
    pub fn commit_if_epoch(
        &mut self,
        plugin: &str,
        expected_epoch: Option<u64>,
        pending: PendingWatch,
    ) -> bool {
        if expected_epoch.is_some_and(|exp| self.epoch(plugin) != exp) {
            return false;
        }
        let key_set: BTreeSet<&str> = pending.keys.iter().map(String::as_str).collect();
        let map_key = (plugin.to_string(), pending.target);
        let told = self.told.entry(map_key).or_default();
        told.at = Some(pending.now);
        told.cursor = pending.next_cursor;
        told.values.retain(|id, _| !key_set.contains(id.0.as_str()) || pending.snapshot.contains_key(id));
        told.values.extend(pending.snapshot);
        true
    }

    /// Records a failed delivery timestamp so retries still obey
    /// [`WATCH_MIN_INTERVAL`] without marking the changed values as delivered.
    pub fn note_attempt_if_epoch(
        &mut self,
        plugin: &str,
        expected_epoch: Option<u64>,
        target: &str,
        now: Instant,
    ) {
        if expected_epoch.is_some_and(|exp| self.epoch(plugin) != exp) {
            return;
        }
        let map_key = (plugin.to_string(), target.to_string());
        self.told.entry(map_key).or_default().at = Some(now);
    }

    /// The keys of [samples] with another value than [plugin] was last told of
    /// [target], or gone since; none sooner than [`WATCH_MIN_INTERVAL`].
    #[cfg(test)]
    pub fn changed(&mut self, plugin: &str, target: &str, samples: Vec<MetricSample>, now: Instant) -> Vec<String> {
        self.changed_if_epoch(plugin, None, target, samples, now)
    }

    /// Like [`Self::changed`], returning empty without modifying state when
    /// [expected_epoch] no longer matches [`Self::epoch`].
    pub fn changed_if_epoch(
        &mut self,
        plugin: &str,
        expected_epoch: Option<u64>,
        target: &str,
        samples: Vec<MetricSample>,
        now: Instant,
    ) -> Vec<String> {
        let Some(pending) = self.peek_if_epoch(plugin, expected_epoch, target, samples, now) else {
            return Vec::new();
        };
        let keys = pending.keys.clone();
        self.commit_if_epoch(plugin, expected_epoch, pending);
        keys
    }

    pub fn forget_plugin(&mut self, plugin: &str) {
        self.told.retain(|(id, _), _| id != plugin);
        let ep = self.plugin_epochs.entry(plugin.to_string()).or_insert(0);
        *ep = ep.wrapping_add(1);
    }

    pub fn forget_target(&mut self, target: &str) {
        self.told.retain(|(_, id), _| id != target);
    }

    pub fn forget_all(&mut self) {
        self.told.clear();
        self.global_epoch = self.global_epoch.wrapping_add(1);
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
        for wrong in ["*", "", "cpu", "core", "core*", "core.*.usage", "other.key", "core..x", "plugin", "plugin.*", "plugin.acme", "plugin.acme.*", "plugin.acme.ups"] {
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

        // Many labeled series on one key count as a single key and never starve later keys.
        let mut many_labels: Vec<MetricSample> =
            (0..80).map(|i| sample("core.a", Some(&format!("d{i}")), 1.0)).collect();
        many_labels.push(sample("core.z", None, 2.0));
        let mut w2 = Watches::default();
        assert_eq!(w2.changed("a", "s", many_labels, start), ["core.a", "core.z"]);
        // Empty initial sample set does not insert a stale entry into `Watches`.
        let mut w3 = Watches::default();
        assert!(w3.changed("a", "s", vec![], start).is_empty());
        assert!(w3.told.is_empty());

        // Epoch check rejects stale writers after forget_plugin / forget_all.
        let ep = w3.epoch("a");
        w3.forget_plugin("a");
        assert!(w3.changed_if_epoch("a", Some(ep), "s", vec![sample("core.x", None, 1.0)], start).is_empty());
        assert!(w3.told.is_empty());
        let ep2 = w3.epoch("a");
        w3.forget_all();
        assert!(w3.changed_if_epoch("a", Some(ep2), "s", vec![sample("core.x", None, 1.0)], start).is_empty());
        assert!(w3.told.is_empty());
    }

    #[test]
    fn round_robin_prevents_starvation_and_uncommitted_peek_retries() {
        let mut watches = Watches::default();
        let start = Instant::now();
        // 80 keys all changing every tick: cursor rotation delivers every key
        // (and gone keys) fairly within 2 ticks instead of starving keys >= 64.
        let batch = |v: f64| (0..80).map(|i| sample(&format!("core.k{i:03}"), None, v)).collect::<Vec<_>>();
        let first = watches.changed("a", "s", batch(1.0), start);
        assert_eq!(first.len(), MAX_KEYS);
        assert!(first.contains(&"core.k000".to_string()));
        let second = watches.changed("a", "s", batch(2.0), start + WATCH_MIN_INTERVAL);
        assert_eq!(second.len(), MAX_KEYS);
        assert!(second.contains(&"core.k079".to_string()), "tail keys must not starve: {second:?}");

        // Peek without commit + note_attempt throttles retry while preserving diff.
        let mut w = Watches::default();
        let ep = w.epoch("a");
        let p1 = w.peek_if_epoch("a", Some(ep), "s", vec![sample("core.state", None, 1.0)], start).unwrap();
        assert_eq!(p1.keys(), ["core.state"]);
        w.note_attempt_if_epoch("a", Some(ep), "s", start);
        // Throttled immediately after failed attempt.
        assert!(w.peek_if_epoch("a", Some(ep), "s", vec![sample("core.state", None, 1.0)], start + Duration::from_secs(1)).is_none());
        // After interval, same steady-state value is still delivered until committed.
        let p2 = w
            .peek_if_epoch("a", Some(ep), "s", vec![sample("core.state", None, 1.0)], start + WATCH_MIN_INTERVAL)
            .unwrap();
        assert_eq!(p2.keys(), ["core.state"]);
        assert!(w.commit_if_epoch("a", Some(ep), p2));
        assert!(
            w.peek_if_epoch("a", Some(ep), "s", vec![sample("core.state", None, 1.0)], start + WATCH_MIN_INTERVAL * 2)
                .is_none()
        );
    }
}
