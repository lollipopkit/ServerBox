//! Standalone `serverbox.battery` plugin for ServerBox App & Monitor.
//!
//! Zero host crate dependencies (`sbm_parser` is NOT imported) and zero `regex`
//! dependency. Exports:
//! - `probes.spec` / `probes.parse`: Slow-tier battery probes across Linux,
//!   macOS, and Windows publishing `plugin.serverbox.battery.*` metrics.
//! - `ui.card`: Compact battery level & state summary card with sparkline;
//!   automatically returns `UiNode::Hidden` when the host has no batteries.
//! - `ui.spec` / `ui.action`: Reactive battery detail page with charge history
//!   chart and per-battery status list.

pub mod model;

use model::{BatteryItem, BatteryStatus};
#[cfg(target_arch = "wasm32")]
use model::summarize;
use sbm_plugin_sdk::{
    UiActionResult, UiActionSpec, UiChartSeries, UiDerived, UiDerivedOp, UiHeaderAction, UiNode,
    UiSpec, UiTone,
    i18n::{Lang, pick_zh_tw},
};
use serde_json::{Value, json};

const MAX_UI_BATTERIES: usize = 32;
#[cfg(target_arch = "wasm32")]
const MAX_METRIC_BATTERIES: usize = 16;
#[cfg(target_arch = "wasm32")]
const MAX_LABEL_BYTES: usize = 64;
#[cfg(target_arch = "wasm32")]
const BATTERY_PROBE_VER: f64 = 2.0;

fn patch_from(obj: Value) -> UiActionResult {
    UiActionResult::from_object(obj)
}

pub use sbm_plugin_sdk::text::truncate_utf8;

fn battery_status_label(status: BatteryStatus, lang: Lang) -> &'static str {
    match status {
        BatteryStatus::Charging => pick_zh_tw(lang, "Charging", "充电中", "充電中"),
        BatteryStatus::Discharging => pick_zh_tw(lang, "Discharging", "放电中", "放電中"),
        BatteryStatus::Full => pick_zh_tw(lang, "Full", "已充满", "已充滿"),
        BatteryStatus::NotCharging => pick_zh_tw(lang, "Not charging", "未充电", "未充電"),
        BatteryStatus::Low => pick_zh_tw(lang, "Low", "电量低", "電量低"),
        BatteryStatus::Critical => pick_zh_tw(lang, "Critical", "电量严重不足", "電量嚴重不足"),
        BatteryStatus::PartiallyCharged => pick_zh_tw(lang, "Partially charged", "部分充电", "部分充電"),
        BatteryStatus::Unknown => pick_zh_tw(lang, "Unknown", "未知", "未知"),
    }
}

pub fn build_spec(lang: Lang) -> UiSpec {
    let root = UiNode::column(
        10.0,
        vec![
            UiNode::time_series_chart_builder(vec![
                UiChartSeries::metric(
                    pick_zh_tw(lang, "Charge", "电量", "電量"),
                    "plugin.serverbox.battery.percent",
                )
                .with_tone(UiTone::Success),
            ])
            .title(pick_zh_tw(lang, "Battery Charge", "电池电量", "電池電量"))
            .window_secs(3600)
            .unit("%")
            .y_max(100.0)
            .height(150.0)
            .build(),
            UiNode::section_header_bound(
                pick_zh_tw(lang, "Batteries", "电池", "電池"),
                "rowCount",
            ),
            UiNode::item_list("battery_list", "rows", "id", "title")
                .subtitle_field("subtitle")
                .subtitle_monospace(true)
                .badge_field("badge")
                .tag_field("tag")
                .meta_field("meta")
                .empty_text(pick_zh_tw(
                    lang,
                    "No batteries detected on this host",
                    "此主机未检测到电池",
                    "此主機未偵測到電池",
                ))
                .empty_icon("battery_full")
                .build(),
        ],
    );

    UiSpec::new(root)
        .init_action("refresh")
        .refresh_action("refresh")
        .header_action(UiHeaderAction::new(
            "refresh",
            pick_zh_tw(lang, "Refresh", "刷新", "重新整理"),
            "refresh",
            UiActionSpec::remote("refresh"),
        ))
        .state("rows", json!([]))
        .derived(UiDerived::new("rowCount", "rows").op(UiDerivedOp::count()))
}

pub fn battery_tone(pct: Option<f64>, status: Option<BatteryStatus>) -> UiTone {
    match status {
        Some(BatteryStatus::Charging | BatteryStatus::Full) => return UiTone::Success,
        Some(BatteryStatus::Critical) => return UiTone::Danger,
        Some(BatteryStatus::Low) => return UiTone::Warning,
        _ => {}
    }
    match pct {
        Some(p) if p <= 15.0 => UiTone::Danger,
        Some(p) if p <= 30.0 => UiTone::Warning,
        Some(_) => UiTone::Success,
        None => UiTone::Neutral,
    }
}

pub fn build_rows(batteries: &[BatteryItem], lang: Lang) -> Vec<Value> {
    batteries
        .iter()
        .take(MAX_UI_BATTERIES)
        .enumerate()
        .map(|(i, b)| {
            let status_text = battery_status_label(b.status, lang);
            let mut sub_parts = vec![status_text.to_string()];
            if let Some(c) = b.cycle {
                sub_parts.push(match lang {
                    Lang::Zh => format!("{c} 次循环"),
                    Lang::ZhTw => format!("{c} 次循環"),
                    _ => format!("{c} cycles"),
                });
            }
            if let Some(t) = &b.tech {
                sub_parts.push(t.clone());
            }
            let badge = b
                .percent
                .map(|p| format!("{p}%"))
                .unwrap_or_else(|| "--".into());
            json!({
                "id": format!("bat:{i}"),
                "title": truncate_utf8(&b.name, 96),
                "subtitle": truncate_utf8(&sub_parts.join(" · "), 160),
                "badge": badge,
                "tag": status_text,
                "meta": b.tech.clone().unwrap_or_default(),
            })
        })
        .collect()
}

pub fn build_refresh_patch(batteries: &[BatteryItem], lang: Lang) -> UiActionResult {
    patch_from(json!({
        "rows": build_rows(batteries, lang),
    }))
}

pub fn build_card_node(
    count: usize,
    percent: Option<f64>,
    state_label: Option<&str>,
    lang: Lang,
) -> UiNode {
    if count == 0 {
        return UiNode::hidden();
    }
    let status = state_label.map(|s| BatteryStatus::parse_linux(Some(s)));
    let localized_state = status.map(|st| battery_status_label(st, lang));
    let mut row = Vec::new();
    if let Some(p) = percent.filter(|v| v.is_finite()) {
        row.push(
            UiNode::badge(format!("{p:.0}%"))
                .icon("battery_full")
                .tone(battery_tone(Some(p), status))
                .build(),
        );
    }
    let caption = match (count, localized_state) {
        (1, Some(st)) if !st.is_empty() => st.to_string(),
        (n, Some(st)) if n > 1 && !st.is_empty() => match lang {
            Lang::Zh => format!("{n} 块电池 · {st}"),
            Lang::ZhTw => format!("{n} 顆電池 · {st}"),
            _ => format!("{n} batteries · {st}"),
        },
        (1, _) => pick_zh_tw(lang, "1 battery", "1 块电池", "1 顆電池").to_string(),
        (n, _) => match lang {
            Lang::Zh => format!("{n} 块电池"),
            Lang::ZhTw => format!("{n} 顆電池"),
            _ => format!("{n} batteries"),
        },
    };
    row.push(UiNode::text(caption).style("caption").build());
    UiNode::column(
        6.0,
        vec![
            UiNode::row(8.0, row),
            UiNode::sparkline_builder()
                .label(pick_zh_tw(lang, "Charge", "电量", "電量"))
                .metric_key("plugin.serverbox.battery.percent")
                .window_secs(3600)
                .tone(battery_tone(percent, status))
                .height(28.0)
                .build(),
        ],
    )
}

#[cfg(target_arch = "wasm32")]
mod guest {
    use super::*;

    wit_bindgen::generate!({
        world: "serverbox:battery/battery@0.1.0",
        path: ["../../crates/sbm_app_runtime/wit", "wit"],
        generate_all,
    });

    use exports::serverbox::battery::api;
    use exports::sbm::app::{probes, ui};
    use sbm::app::{host, metrics, shell};
    use sbm::app::types::{Error, Os};

    fn current_lang() -> Lang {
        Lang::from_tag(&host::locale())
    }

    struct BatteryPlugin;

    fn probe_live_batteries() -> Result<Vec<BatteryItem>, Error> {
        let out = shell::exec(model::LIVE_BATTERY_CMD, None)?;
        let stdout = String::from_utf8_lossy(&out.stdout);
        let trimmed = stdout.trim_start_matches('\u{FEFF}').trim();
        if trimmed.is_empty() {
            if out.status != 0 {
                // Fallback for native Windows hosts (`cmd.exe` rejects POSIX syntax).
                let win_out = shell::exec(model::WINDOWS_BATTERY_CMD, None)?;
                let win_stdout = String::from_utf8_lossy(&win_out.stdout);
                let win_trimmed = win_stdout.trim_start_matches('\u{FEFF}').trim();
                if win_trimmed.is_empty() {
                    if win_out.status != 0 {
                        return Err(Error::Internal("battery live probe failed".into()));
                    }
                    return Ok(Vec::new());
                }
                return Ok(model::parse_windows_batteries(win_trimmed));
            }
            return Ok(Vec::new());
        }
        if trimmed.starts_with('{') || trimmed.starts_with('[') {
            return Ok(model::parse_windows_batteries(trimmed));
        }
        if trimmed.contains("POWER_SUPPLY_") {
            return Ok(model::parse_linux_batteries(&stdout));
        }
        Ok(model::parse_darwin_pmset(&stdout))
    }

    fn publish_batteries(batteries: &[BatteryItem]) -> Result<(), Error> {
        let (count, pct, status) = summarize(batteries);
        let mut samples = Vec::new();
        samples.push(metrics::MetricSample {
            key: "plugin.serverbox.battery.count".into(),
            labels: Vec::new(),
            value: metrics::MetricValue::Gauge(count as f64),
            ts_ms: 0,
            unit: None,
        });
        samples.push(metrics::MetricSample {
            key: "plugin.serverbox.battery.probe_ver".into(),
            labels: Vec::new(),
            value: metrics::MetricValue::Gauge(BATTERY_PROBE_VER),
            ts_ms: 0,
            unit: None,
        });
        if let Some(p) = pct {
            samples.push(metrics::MetricSample {
                key: "plugin.serverbox.battery.percent".into(),
                labels: Vec::new(),
                value: metrics::MetricValue::Gauge(p),
                ts_ms: 0,
                unit: Some("%".into()),
            });
        }
        if let Some(st) = status {
            samples.push(metrics::MetricSample {
                key: "plugin.serverbox.battery.state".into(),
                labels: Vec::new(),
                value: metrics::MetricValue::State(st.label().into()),
                ts_ms: 0,
                unit: None,
            });
        }
        for (i, b) in batteries.iter().take(MAX_METRIC_BATTERIES).enumerate() {
            if let Some(p) = b.percent {
                let name = if b.name.is_empty() {
                    format!("bat{i}")
                } else {
                    truncate_utf8(&b.name, MAX_LABEL_BYTES)
                };
                samples.push(metrics::MetricSample {
                    key: "plugin.serverbox.battery.charge".into(),
                    labels: vec![("name".into(), name)],
                    value: metrics::MetricValue::Gauge(p as f64),
                    ts_ms: 0,
                    unit: Some("%".into()),
                });
            }
        }
        metrics::publish(&samples)
    }

    impl api::Guest for BatteryPlugin {
        fn get_batteries() -> Result<String, Error> {
            let bats = probe_live_batteries()?;
            let _ = publish_batteries(&bats);
            serde_json::to_string(&bats).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    impl ui::Guest for BatteryPlugin {
        fn spec() -> Result<String, Error> {
            build_spec(current_lang())
                .to_json()
                .map_err(|e| Error::Internal(e.to_string()))
        }

        fn action(action_id: String, _payload: String) -> Result<String, Error> {
            let lang = current_lang();
            let res = match action_id.as_str() {
                "refresh" => {
                    let bats = probe_live_batteries()?;
                    let _ = publish_batteries(&bats);
                    build_refresh_patch(&bats, lang)
                }
                _ => UiActionResult::new(),
            };
            res.to_json().map_err(|e| Error::Internal(e.to_string()))
        }

        fn card() -> Result<String, Error> {
            let lang = current_lang();
            if let Ok(samples) = metrics::query_latest("plugin.serverbox.battery.") {
                let count_sample = samples.iter().find_map(|s| {
                    if s.key == "plugin.serverbox.battery.count"
                        && let metrics::MetricValue::Gauge(v) = s.value
                    {
                        Some((v.max(0.0).round() as usize, s.ts_ms))
                    } else {
                        None
                    }
                });
                if let Some((count, batch_ts)) = count_sample {
                    if count == 0 {
                        // Only trust a cached 0 written by the current probe version
                        // (which includes WSL2 Windows fallback), avoiding stale 0.2.2
                        // caches on WSL2 hosts after upgrading.
                        let has_current_ver = samples.iter().any(|s| {
                            s.key == "plugin.serverbox.battery.probe_ver"
                                && s.ts_ms >= batch_ts
                                && matches!(
                                    s.value,
                                    metrics::MetricValue::Gauge(v) if v >= BATTERY_PROBE_VER
                                )
                        });
                        if has_current_ver {
                            return serde_json::to_string(&UiNode::hidden())
                                .map_err(|e| Error::Internal(e.to_string()));
                        }
                    } else {
                        let mut percent: Option<f64> = None;
                        let mut state_label: Option<String> = None;
                        for s in &samples {
                            if s.ts_ms < batch_ts {
                                continue;
                            }
                            match (&s.key[..], &s.value) {
                                (
                                    "plugin.serverbox.battery.percent",
                                    metrics::MetricValue::Gauge(v),
                                ) if v.is_finite() => {
                                    percent = Some(*v);
                                }
                                (
                                    "plugin.serverbox.battery.state",
                                    metrics::MetricValue::State(st),
                                ) => {
                                    state_label = Some(st.clone());
                                }
                                _ => {}
                            }
                        }
                        let node = build_card_node(count, percent, state_label.as_deref(), lang);
                        return serde_json::to_string(&node)
                            .map_err(|e| Error::Internal(e.to_string()));
                    }
                }
            }

            let Ok(bats) = probe_live_batteries() else {
                return serde_json::to_string(&UiNode::hidden())
                    .map_err(|e| Error::Internal(e.to_string()));
            };
            let _ = publish_batteries(&bats);
            let (count, pct, status) = summarize(&bats);
            let node = build_card_node(count, pct, status.map(BatteryStatus::label), lang);
            serde_json::to_string(&node).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    impl probes::Guest for BatteryPlugin {
        fn spec() -> Result<Vec<probes::ProbeDef>, Error> {
            Ok(vec![
                probes::ProbeDef {
                    id: "battery-linux".into(),
                    os: vec![Os::Linux],
                    source: probes::ProbeSource::ExecCmd(model::LINUX_BATTERY_CMD.into()),
                    tier: probes::ProbeTier::Slow,
                    priority: 75,
                    dedup_key: Some("linux:power-supply".into()),
                    requires_root: false,
                    timeout_ms: 8000,
                },
                probes::ProbeDef {
                    id: "battery-darwin".into(),
                    os: vec![Os::Darwin],
                    source: probes::ProbeSource::ExecCmd(model::DARWIN_BATTERY_CMD.into()),
                    tier: probes::ProbeTier::Slow,
                    priority: 75,
                    dedup_key: Some("darwin:pmset-batt".into()),
                    requires_root: false,
                    timeout_ms: 3000,
                },
                probes::ProbeDef {
                    id: "battery-win".into(),
                    os: vec![Os::Windows],
                    source: probes::ProbeSource::ExecCmd(model::WINDOWS_BATTERY_CMD.into()),
                    tier: probes::ProbeTier::Slow,
                    priority: 75,
                    dedup_key: Some("windows:wmi-battery".into()),
                    requires_root: false,
                    timeout_ms: 8000,
                },
            ])
        }

        fn parse(results: Vec<probes::ProbeResult>) -> Result<(), Error> {
            let mut bats = Vec::new();
            let mut saw_ok = false;
            let mut saw_failed = false;
            for item in results {
                match item.payload {
                    probes::ProbePayload::CmdOutput(out) => {
                        if out.status != 0 {
                            saw_failed = true;
                            continue;
                        }
                        saw_ok = true;
                        let stdout = String::from_utf8_lossy(&out.stdout);
                        let trimmed = stdout.trim_start_matches('\u{FEFF}').trim();
                        match item.probe_id.as_str() {
                            "battery-linux" => {
                                if trimmed.starts_with('{') || trimmed.starts_with('[') {
                                    bats.extend(model::parse_windows_batteries(trimmed));
                                } else {
                                    bats.extend(model::parse_linux_batteries(&stdout));
                                }
                            }
                            "battery-darwin" => bats.extend(model::parse_darwin_pmset(&stdout)),
                            "battery-win" => bats.extend(model::parse_windows_batteries(trimmed)),
                            _ => {}
                        }
                    }
                    probes::ProbePayload::Failed(_) => saw_failed = true,
                    probes::ProbePayload::Files(_) => {}
                }
            }
            if !saw_ok || saw_failed {
                return Ok(());
            }
            publish_batteries(&bats)
        }
    }

    export!(BatteryPlugin);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn spec_roundtrips_and_card_hides_when_absent() {
        let json_str = build_spec(Lang::En).to_json().expect("spec json");
        let parsed: Value = serde_json::from_str(&json_str).expect("valid json");
        assert_eq!(parsed["initAction"], "refresh");
        assert_eq!(build_card_node(0, Some(80.0), Some("Charging"), Lang::En), UiNode::hidden());
        assert_ne!(build_card_node(1, Some(80.0), Some("Charging"), Lang::En), UiNode::hidden());
        assert!(build_spec(Lang::Zh).to_json().expect("zh spec").contains("电池电量"));
        assert!(build_spec(Lang::ZhTw).to_json().expect("zh-tw spec").contains("電池電量"));
    }
}
