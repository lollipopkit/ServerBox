//! Alert rules over the metrics installed apps publish (`sbm:app/metrics`): type
//! `plugin`, the matcher naming the metric.

use std::collections::HashSet;
use std::time::Duration;

use sbm_app_runtime::metrics::{
    MAX_KEY_LEN, MAX_LABEL_LEN, MAX_LABELS_PER_SAMPLE, MetricSample, MetricStore, MetricValue,
    valid_label_key, valid_metric_key,
};
use tracing::warn;

use crate::core::config::MonitoringRule;
use crate::monitoring::threshold::{Threshold, ThresholdType};

/// A reading older than this is none: what an app stopped measuring neither
/// fires nor keeps a rule firing.
const MAX_AGE: Duration = Duration::from_secs(600);

/// What a matcher names: a key, and the labels a series has to have
/// (`plugin.acme.disk.wear{disk=sda}`).
#[derive(Debug, PartialEq, Eq)]
struct Series<'a> {
    key: &'a str,
    labels: Vec<(&'a str, &'a str)>,
}

/// Maximum matcher length accepted before splitting labels.
const MAX_MATCHER_LEN: usize = MAX_KEY_LEN + 2 + MAX_LABELS_PER_SAMPLE * (MAX_LABEL_LEN * 2 + 4);

impl<'a> Series<'a> {
    fn parse(matcher: &'a str) -> Option<Self> {
        let matcher = matcher.trim();
        if matcher.is_empty() || matcher.len() > MAX_MATCHER_LEN {
            return None;
        }
        let (key, raw_labels) = match matcher.split_once('{') {
            None => {
                if matcher.contains('}') {
                    return None;
                }
                (matcher, None)
            }
            Some((key, rest)) => {
                let inner = rest.strip_suffix('}')?;
                if inner.contains('{') || inner.contains('}') {
                    return None;
                }
                (key.trim_end(), Some(inner))
            }
        };
        if !valid_metric_key(key) || !key.starts_with("plugin.") || key.split('.').count() < 4 {
            return None;
        }
        let mut labels = Vec::new();
        if let Some(inner) = raw_labels {
            let trimmed = inner.trim();
            if trimmed.is_empty() {
                return None;
            }
            let mut seen = HashSet::new();
            for part in trimmed.split(',') {
                if labels.len() >= MAX_LABELS_PER_SAMPLE {
                    return None;
                }
                let (name, value) = part.split_once('=')?;
                let (name, value) = (name.trim(), value.trim());
                if !valid_label_key(name) || value.is_empty() || value.len() > MAX_LABEL_LEN {
                    return None;
                }
                if !seen.insert(name) {
                    return None;
                }
                labels.push((name, value));
            }
        }
        Some(Self { key, labels })
    }

    fn is(&self, sample: &MetricSample) -> bool {
        sample.key == self.key
            && self.labels.iter().all(|(name, value)| sample.labels.iter().any(|(n, v)| n == name && v == value))
    }
}

/// Whether [`check`] can compare [rule]: a matcher that names a metric, and a
/// threshold for a number or a state. Which of them the metric is, only what is
/// published says.
pub fn validate(rule: &MonitoringRule) -> Result<(), String> {
    if Series::parse(&rule.matcher).is_none() {
        return Err(format!("Invalid plugin metric matcher: {}", rule.matcher));
    }
    let threshold = rule.threshold.trim();
    let state = threshold.strip_prefix("!=").or_else(|| threshold.strip_prefix('='));
    if state.is_some_and(|state| !state.trim().is_empty()) || Threshold::parse_any(threshold).is_ok() {
        Ok(())
    } else {
        Err(format!("Invalid threshold format: {}", rule.threshold))
    }
}

/// Whether [rule] fires on what is published at [now_ms], and the readings as
/// they are compared: those that fire, else all of the metric's.
pub fn check(rule: &MonitoringRule, published: &MetricStore, now_ms: u64) -> (bool, f64, String) {
    let none = (false, 0.0, "--".to_string());
    let Some(series) = Series::parse(&rule.matcher) else {
        warn!("Invalid plugin metric matcher: {}", rule.matcher);
        return none;
    };
    let samples: Vec<_> = published
        .host_query_latest("local", series.key)
        .into_iter()
        .filter(|s| series.is(s) && now_ms.saturating_sub(s.ts_ms) <= MAX_AGE.as_millis() as u64)
        .collect();
    let mut comparable = Vec::new();
    let mut firing = Vec::new();
    for sample in &samples {
        match judge(&rule.threshold, &sample.value) {
            Some(true) => {
                comparable.push(sample);
                firing.push(sample);
            }
            Some(false) => {
                comparable.push(sample);
            }
            None => {
                warn!("Threshold {} does not fit {}", rule.threshold, sample.key);
            }
        }
    }
    let shown: Vec<_> = if firing.is_empty() { comparable } else { firing.clone() };
    let Some(first) = shown.first() else { return none };
    let text = shown.iter().take(3).map(|s| reading(s)).collect::<Vec<_>>().join(", ");
    (!firing.is_empty(), first.value.as_f64().unwrap_or_default(), text)
}

/// Whether [value] is what [threshold] asks for; none when the two do not go
/// together.
fn judge(threshold: &str, value: &MetricValue) -> Option<bool> {
    let threshold = threshold.trim();
    match value {
        MetricValue::State(state) | MetricValue::Text(state) => {
            let (negated, expected) = match threshold.strip_prefix("!=") {
                Some(other) => (true, other.trim()),
                None => (false, threshold.strip_prefix('=')?.trim()),
            };
            if expected.is_empty() {
                return None;
            }
            Some(if negated { state != expected } else { state == expected })
        }
        MetricValue::Gauge(_) | MetricValue::Counter(_) | MetricValue::Ratio(_) => {
            let threshold = Threshold::parse_any(threshold).ok()?;
            let percent = threshold.threshold_type == ThresholdType::Percent && matches!(value, MetricValue::Ratio(_));
            Some(threshold.is_true(value.as_f64()? * if percent { 100.0 } else { 1.0 }))
        }
    }
}

/// [sample]'s value, after the labels that tell it from others of its key.
fn reading(sample: &MetricSample) -> String {
    let value = match &sample.value {
        MetricValue::Ratio(v) => format!("{:.2}%", v * 100.0),
        MetricValue::Gauge(v) => {
            let rounded = if v.abs() < 1e15 { (v * 100.0).round() / 100.0 } else { *v };
            let normalized = if rounded == 0.0 { 0.0 } else { rounded };
            format!("{normalized}")
        }
        MetricValue::Counter(v) => v.to_string(),
        MetricValue::Text(text) | MetricValue::State(text) => text.clone(),
    };
    let unit = match (&sample.value, sample.unit.as_deref()) {
        (MetricValue::Gauge(_) | MetricValue::Counter(_), Some("%")) => "%".to_string(),
        (MetricValue::Gauge(_) | MetricValue::Counter(_), Some(unit)) => format!(" {unit}"),
        _ => String::new(),
    };
    let labels: Vec<_> = sample.labels.iter().map(|(_, value)| value.as_str()).collect();
    if labels.is_empty() { format!("{value}{unit}") } else { format!("{}: {value}{unit}", labels.join(" ")) }
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: u64 = 1_000_000_000;

    /// A key's last part, labels, value, unit and time.
    type Published<'a> = (&'a str, &'a [(&'a str, &'a str)], MetricValue, Option<&'a str>, u64);

    fn store(samples: Vec<Published>) -> MetricStore {
        let store = MetricStore::new();
        let samples = samples
            .into_iter()
            .map(|(key, labels, value, unit, ts_ms)| MetricSample {
                key: format!("plugin.acme.ups.{key}"),
                labels: labels.iter().map(|(n, v)| (n.to_string(), v.to_string())).collect(),
                value,
                ts_ms,
                unit: unit.map(Into::into),
            })
            .collect();
        store.publish_plugin("local", "acme.ups", samples).unwrap();
        store
    }

    fn rule(matcher: &str, threshold: &str) -> MonitoringRule {
        MonitoringRule { name: "ups".into(), monitor_type: "plugin".into(), threshold: threshold.into(), matcher: matcher.into() }
    }

    #[test]
    fn a_matcher_names_a_key_and_labels() {
        let series = |matcher| Series::parse(matcher).map(|s| (s.key, s.labels));
        assert_eq!(series("plugin.a.b.c"), Some(("plugin.a.b.c", vec![])));
        assert_eq!(series(" plugin.a.b.c{disk=sda, kind = x} "), Some(("plugin.a.b.c", vec![("disk", "sda"), ("kind", "x")])));
        for wrong in [
            "",
            "cpu",
            "core.cpu.usage",
            "plugin.",
            "plugin.a",
            "plugin.a.b",
            "plugin.A.b.c",
            "plugin.a..b.c",
            "plugin.a.b.c}",
            "plugin.a.b.c{}",
            "plugin.a.b.c{disk}",
            "plugin.a.b.c{disk=}",
            "plugin.a.b.c{=sda}",
            "plugin.a.b.c{BAD=sda}",
            "plugin.a.b.c{disk=sda,disk=sdb}",
            "plugin.a.b.c{disk=sda,}",
            "plugin.a.b.c{disk=sda}{kind=x}",
            "plugin.a.b.c{disk=sda",
        ] {
            assert_eq!(series(wrong), None, "{wrong}");
        }
    }

    #[test]
    fn empty_state_targets_and_extreme_gauges_are_handled_safely() {
        assert_eq!(judge("=", &MetricValue::State(String::new())), None);
        assert_eq!(judge("!=", &MetricValue::State("ok".into())), None);
        assert_eq!(judge("= ", &MetricValue::Text("ok".into())), None);
        assert_eq!(judge("!= ", &MetricValue::Text("ok".into())), None);

        let neg_zero = MetricSample {
            key: "plugin.acme.ups.temp".into(),
            labels: vec![],
            value: MetricValue::Gauge(-0.001),
            ts_ms: NOW,
            unit: None,
        };
        assert_eq!(reading(&neg_zero), "0");

        let huge = MetricSample {
            key: "plugin.acme.ups.huge".into(),
            labels: vec![],
            value: MetricValue::Gauge(1e308),
            ts_ms: NOW,
            unit: None,
        };
        assert!(!reading(&huge).contains("inf"));

        // Padded percent/unit thresholds parse identically to trimmed ones.
        assert_eq!(validate(&rule("plugin.acme.ups.load", " >80% ")), Ok(()));
    }

    #[test]
    fn a_reading_is_compared_as_what_it_is() {
        let published = store(vec![
            ("charge", &[], MetricValue::Ratio(0.18), None, NOW),
            ("volts", &[], MetricValue::Gauge(218.456), Some("V"), NOW),
            ("load", &[], MetricValue::Gauge(81.0), Some("%"), NOW),
            ("sent", &[], MetricValue::Counter(3 << 20), None, NOW),
            ("state", &[], MetricValue::State("on battery".into()), None, NOW),
        ]);
        for (key, threshold, fires, shown) in [
            ("charge", "<20%", true, "18.00%"),
            ("charge", "<0.1", false, "18.00%"),
            ("volts", "<220", true, "218.46 V"),
            ("volts", ">=220", false, "218.46 V"),
            ("load", ">80%", true, "81%"),
            ("load", "!=80%", true, "81%"),
            ("load", "!=81%", false, "81%"),
            ("volts", "!=0", true, "218.46 V"),
            ("sent", ">2m", true, "3145728"),
            ("state", "=on battery", true, "on battery"),
            ("state", "!=on battery", false, "on battery"),
            ("state", "!=online", true, "on battery"),
        ] {
            let (fired, _, text) = check(&rule(&format!("plugin.acme.ups.{key}"), threshold), &published, NOW);
            assert_eq!((fired, text.as_str()), (fires, shown), "{key} {threshold}");
        }
        // Built-in host metric thresholds still reject `!=`.
        assert!(Threshold::parse("!=80%").is_err());
        // What cannot be compared says nothing.
        for (key, threshold) in [("state", ">5"), ("charge", "=low"), ("charge", ""), ("volts", ">x")] {
            assert_eq!(check(&rule(&format!("plugin.acme.ups.{key}"), threshold), &published, NOW), (false, 0.0, "--".into()), "{key} {threshold}");
        }
    }

    #[test]
    fn a_rule_that_could_never_fire_is_refused() {
        let key = "plugin.acme.ups.load";
        for threshold in ["<20%", "<0.1", ">=220", ">2m", ">10m/s", ">=70c", "=on battery", "!=online", " >5 "] {
            assert_eq!(validate(&rule(key, threshold)), Ok(()), "{threshold}");
        }
        for threshold in ["", ">", "=", "!= ", ">x", ">nan", ">=online"] {
            assert!(validate(&rule(key, threshold)).is_err(), "{threshold}");
        }
        assert_eq!(validate(&rule(&format!("{key}{{disk=sda}}"), ">5")), Ok(()));
        for matcher in ["", "cpu", "core.cpu.usage", "plugin.a.b.c{disk}"] {
            assert!(validate(&rule(matcher, ">5")).is_err(), "{matcher}");
        }
    }

    #[test]
    fn one_series_of_several_is_enough_and_is_named() {
        let published = store(vec![
            ("wear", &[("disk", "sda")], MetricValue::Gauge(20.0), None, NOW),
            ("wear", &[("disk", "sdb")], MetricValue::Gauge(95.0), None, NOW),
            ("wearout", &[], MetricValue::Gauge(99.0), None, NOW),
        ]);
        let of = |matcher: &str| check(&rule(matcher, ">90"), &published, NOW);
        assert_eq!(of("plugin.acme.ups.wear"), (true, 95.0, "sdb: 95".into()));
        assert_eq!(of("plugin.acme.ups.wear{disk=sda}"), (false, 20.0, "sda: 20".into()));
        assert_eq!(of("plugin.acme.ups.wear{disk=sdc}"), (false, 0.0, "--".into()));
    }

    #[test]
    fn an_old_reading_is_none() {
        let published = store(vec![("load", &[], MetricValue::Gauge(99.0), None, NOW)]);
        let at = |now: u64| check(&rule("plugin.acme.ups.load", ">1"), &published, now).0;
        assert!(at(NOW + 599_000));
        assert!(!at(NOW + 601_000));
    }
}
