//! Standalone `serverbox.sensors` plugin for ServerBox App & Monitor.
//!
//! Zero host crate dependencies: collects Linux `lm-sensors`/sysfs and Windows
//! WMI thermal zone / `Win32_TemperatureProbe` readings via host-orchestrated
//! probes, publishes
//! numeric temperature series (`plugin.serverbox.sensors.*`), auto-hides `card()` on
//! hosts without hardware sensors, and renders a reactive sensor explorer with
//! multi-day history charts on Monitor-backed hosts.

pub mod model;

use model::{SensorChip, SensorKind};
#[cfg(target_arch = "wasm32")]
use model::summarize;
use sbm_plugin_sdk::{
    UiActionResult, UiActionSpec, UiChartSeries, UiDerived, UiDerivedOp, UiHeaderAction, UiNode,
    UiOption, UiSpec, UiTone,
    i18n::{Lang, pick_zh_tw},
};
use serde_json::{Value, json};

#[cfg(target_arch = "wasm32")]
const MAX_METRIC_SENSORS: usize = 32;
#[cfg(target_arch = "wasm32")]
const SENSORS_PROBE_VER: f64 = 3.0;

fn patch_from(obj: Value) -> UiActionResult {
    UiActionResult::from_object(obj)
}

pub fn build_spec(lang: Lang) -> UiSpec {
    let root = UiNode::column(
        10.0,
        vec![
            UiNode::time_series_chart_builder(vec![
                UiChartSeries::metric(
                    pick_zh_tw(lang, "Peak", "最高", "最高"),
                    "plugin.serverbox.sensors.max_temp",
                )
                .with_tone(UiTone::Warning),
            ])
            .title(pick_zh_tw(
                lang,
                "Peak Sensor Temperature",
                "最高传感器温度",
                "最高感測器溫度",
            ))
            .window_secs(300)
            .unit("°C")
            .height(150.0)
            .build(),
            UiNode::search_bar(
                "sensors_search",
                "query",
                pick_zh_tw(
                    lang,
                    "Filter chips, adapters, or sensor labels...",
                    "筛选芯片、适配器或传感器名称...",
                    "篩選晶片、介面卡或感測器名稱...",
                ),
            ),
            UiNode::chip_group(
                "kind_filter",
                vec![
                    UiOption::new("all", pick_zh_tw(lang, "All", "全部", "全部")),
                    UiOption::new("temp", pick_zh_tw(lang, "Temp", "温度", "溫度")),
                    UiOption::new("fan", pick_zh_tw(lang, "Fan", "风扇", "風扇")),
                    UiOption::new("power", pick_zh_tw(lang, "Power", "功耗", "功耗")),
                    UiOption::new("voltage", pick_zh_tw(lang, "Voltage", "电压", "電壓")),
                ],
            )
            .selected(["all"])
            .bind("kindFilter")
            .build(),
            UiNode::section_header_bound(
                pick_zh_tw(lang, "Readings", "读数", "讀數"),
                "filteredCount",
            ),
            UiNode::item_list("sensors_list", "filteredRows", "id", "title")
                .subtitle_field("subtitle")
                .subtitle_monospace(true)
                .badge_field("badge")
                .tag_field("tag")
                .meta_field("meta")
                .empty_text(pick_zh_tw(
                    lang,
                    "No hardware sensors detected",
                    "未检测到硬件传感器",
                    "未偵測到硬體感測器",
                ))
                .empty_icon("thermostat")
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
        .state("query", json!(""))
        .state("kindFilter", json!("all"))
        .state("rows", json!([]))
        .derived(
            UiDerived::new("filteredRows", "rows")
                .op(
                    UiDerivedOp::filter_eq("kind")
                        .with_value_key("kindFilter")
                        .with_ignore_values(["all"]),
                )
                .op(UiDerivedOp::search(
                    "query",
                    ["title", "subtitle", "tag", "meta"],
                )),
        )
        .derived(UiDerived::new("filteredCount", "filteredRows").op(UiDerivedOp::count()))
}

const MAX_UI_ROWS: usize = 500;
#[cfg(target_arch = "wasm32")]
const MAX_LABEL_BYTES: usize = 64;

/// Truncates a string to at most `max_bytes` UTF-8 bytes on a valid char boundary.
pub use sbm_plugin_sdk::text::truncate_utf8;

fn sensor_kind_label(kind: SensorKind, lang: Lang) -> &'static str {
    match kind {
        SensorKind::Temp => pick_zh_tw(lang, "Temp", "温度", "溫度"),
        SensorKind::Fan => pick_zh_tw(lang, "Fan", "风扇", "風扇"),
        SensorKind::Voltage => pick_zh_tw(lang, "Voltage", "电压", "電壓"),
        SensorKind::Power => pick_zh_tw(lang, "Power", "功耗", "功耗"),
        SensorKind::Other => pick_zh_tw(lang, "Other", "其他", "其他"),
    }
}

pub fn build_rows(chips: &[SensorChip], lang: Lang) -> Vec<Value> {
    let mut rows = Vec::new();
    for (ci, chip) in chips.iter().enumerate() {
        for (ri, r) in chip.readings.iter().enumerate() {
            if rows.len() >= MAX_UI_ROWS {
                return rows;
            }
            let primary = r.raw_value.split('(').next().unwrap_or(&r.raw_value).trim();
            let extra = r
                .raw_value
                .split_once('(')
                .map(|(_, rest)| format!("({rest}"))
                .unwrap_or_default();
            let subtitle = if extra.is_empty() {
                format!("{} · {}", chip.device, chip.adapter)
            } else {
                format!("{} · {extra}", chip.device)
            };
            rows.push(json!({
                "id": format!("{ci}:{ri}"),
                "title": truncate_utf8(&r.label, 96),
                "subtitle": truncate_utf8(&subtitle, 160),
                "badge": truncate_utf8(primary, 48),
                "tag": truncate_utf8(&chip.device, 64),
                "meta": sensor_kind_label(r.kind, lang),
                "kind": r.kind.as_str(),
            }));
        }
    }
    rows
}

pub fn build_refresh_patch(chips: &[SensorChip], lang: Lang) -> UiActionResult {
    let rows = build_rows(chips, lang);
    patch_from(json!({
        "rows": rows,
    }))
}

pub fn temp_tone(celsius: f64) -> UiTone {
    if celsius >= 85.0 {
        UiTone::Danger
    } else if celsius >= 70.0 {
        UiTone::Warning
    } else {
        UiTone::Success
    }
}

pub fn build_card_node(
    chip_count: usize,
    max_temp: Option<f64>,
    hottest_label: Option<&str>,
    lang: Lang,
) -> UiNode {
    if chip_count == 0 {
        return UiNode::hidden();
    }
    let mut row = Vec::new();
    if let Some(t) = max_temp.filter(|v| v.is_finite()) {
        row.push(
            UiNode::badge(format!("{t:.1}°C"))
                .icon("thermostat")
                .tone(temp_tone(t))
                .build(),
        );
    }
    let caption = match (chip_count, hottest_label) {
        (n, Some(lbl)) if n > 0 => match lang {
            Lang::Zh => format!("{n} 个芯片 · {lbl}"),
            Lang::ZhTw => format!("{n} 個晶片 · {lbl}"),
            _ => format!("{n} chips · {lbl}"),
        },
        (n, None) if n > 0 => match lang {
            Lang::Zh => format!("{n} 个传感器芯片"),
            Lang::ZhTw => format!("{n} 個感測器晶片"),
            _ => format!("{n} sensor chips"),
        },
        (_, Some(lbl)) => lbl.to_string(),
        _ => pick_zh_tw(lang, "Hardware sensors", "硬件传感器", "硬體感測器").to_string(),
    };
    row.push(UiNode::text(caption).style("caption").build());
    UiNode::column(
        6.0,
        vec![
            UiNode::row(8.0, row),
            UiNode::sparkline_builder()
                .label(pick_zh_tw(lang, "Peak", "最高", "最高"))
                .metric_key("plugin.serverbox.sensors.max_temp")
                .window_secs(300)
                .tone_opt(max_temp.map(temp_tone))
                .height(28.0)
                .build(),
        ],
    )
}

#[cfg(target_arch = "wasm32")]
mod guest {
    use super::*;

    wit_bindgen::generate!({
        world: "serverbox:sensors/sensors@0.1.0",
        path: ["../../crates/sbm_app_runtime/wit", "wit"],
        generate_all,
    });

    use exports::serverbox::sensors::api;
    use exports::sbm::app::{probes, ui};
    use sbm::app::{host, metrics, shell};
    use sbm::app::types::{Error, Os};

    fn current_lang() -> Lang {
        Lang::from_tag(&host::locale())
    }

    struct SensorsPlugin;

    fn probe_live_chips() -> Result<Vec<SensorChip>, Error> {
        let out = shell::exec(model::LIVE_SENSORS_CMD, None)?;
        let stdout = String::from_utf8_lossy(&out.stdout);
        let trimmed = stdout.trim_start_matches('\u{FEFF}').trim();
        if out.status != 0 {
            if trimmed.is_empty() {
                // Fallback for native Windows hosts (`cmd.exe` rejects POSIX syntax).
                let win_out = shell::exec(model::WINDOWS_SENSORS_CMD, None)?;
                if win_out.status != 0 {
                    return Err(Error::Internal("sensors live probe failed".into()));
                }
                let win_stdout = String::from_utf8_lossy(&win_out.stdout);
                let win_trimmed = win_stdout.trim_start_matches('\u{FEFF}').trim();
                if win_trimmed.is_empty() {
                    return Ok(Vec::new());
                }
                return Ok(model::parse_windows_probes(win_trimmed));
            }
            return Err(Error::Internal("sensors live probe failed".into()));
        }
        if trimmed.is_empty() {
            return Ok(Vec::new());
        }
        if trimmed.starts_with('{') || trimmed.starts_with('[') {
            return Ok(model::parse_windows_probes(trimmed));
        }
        Ok(model::parse_lm_sensors(&stdout))
    }

    fn publish_chips(chips: &[SensorChip]) -> Result<(), Error> {
        let (chip_count, _, max_temp, _) = summarize(chips);
        let mut samples = Vec::new();
        samples.push(metrics::MetricSample {
            key: "plugin.serverbox.sensors.chip_count".into(),
            labels: Vec::new(),
            value: metrics::MetricValue::Gauge(chip_count as f64),
            ts_ms: 0,
            unit: None,
        });
        samples.push(metrics::MetricSample {
            key: "plugin.serverbox.sensors.probe_ver".into(),
            labels: Vec::new(),
            value: metrics::MetricValue::Gauge(SENSORS_PROBE_VER),
            ts_ms: 0,
            unit: None,
        });
        if let Some(mt) = max_temp {
            samples.push(metrics::MetricSample {
                key: "plugin.serverbox.sensors.max_temp".into(),
                labels: Vec::new(),
                value: metrics::MetricValue::Gauge(mt),
                ts_ms: 0,
                unit: Some("°C".into()),
            });
        }
        let mut temp_readings: Vec<(&str, &str, f64)> = Vec::new();
        for chip in chips {
            for r in &chip.readings {
                if r.kind == SensorKind::Temp
                    && let Some(c) = r.celsius
                {
                    temp_readings.push((&chip.device, &r.label, c));
                }
            }
        }
        // Keep hottest sensors first so cardinality stays bounded.
        temp_readings.sort_by(|a, b| b.2.total_cmp(&a.2));
        for (chip, label, c) in temp_readings.into_iter().take(MAX_METRIC_SENSORS) {
            samples.push(metrics::MetricSample {
                key: "plugin.serverbox.sensors.temp".into(),
                labels: vec![
                    ("chip".into(), truncate_utf8(chip, MAX_LABEL_BYTES)),
                    ("sensor".into(), truncate_utf8(label, MAX_LABEL_BYTES)),
                ],
                value: metrics::MetricValue::Gauge(c),
                ts_ms: 0,
                unit: Some("°C".into()),
            });
        }
        metrics::publish(&samples)
    }

    impl api::Guest for SensorsPlugin {
        fn get_chips() -> Result<String, Error> {
            let chips = probe_live_chips()?;
            let _ = publish_chips(&chips);
            serde_json::to_string(&chips).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    impl ui::Guest for SensorsPlugin {
        fn spec() -> Result<String, Error> {
            build_spec(current_lang())
                .to_json()
                .map_err(|e| Error::Internal(e.to_string()))
        }

        fn action(action_id: String, _payload: String) -> Result<String, Error> {
            let lang = current_lang();
            let res = match action_id.as_str() {
                "refresh" => {
                    let chips = probe_live_chips()?;
                    let _ = publish_chips(&chips);
                    build_refresh_patch(&chips, lang)
                }
                _ => UiActionResult::new(),
            };
            res.to_json().map_err(|e| Error::Internal(e.to_string()))
        }

        fn card() -> Result<String, Error> {
            if let Ok(samples) = metrics::query_latest("plugin.serverbox.sensors.") {
                let chip_count_sample = samples.iter().find_map(|s| {
                    if s.key == "plugin.serverbox.sensors.chip_count"
                        && let metrics::MetricValue::Gauge(v) = s.value
                    {
                        Some((v.max(0.0).round() as usize, s.ts_ms))
                    } else {
                        None
                    }
                });
                if let Some((chip_count, batch_ts)) = chip_count_sample {
                    if chip_count == 0 {
                        // Only honor a cached 0 when it was written by the current probe
                        // version (which includes sysfs fallback), avoiding stale 0.2.0
                        // caches without repeatedly re-probing hosts that truly lack sensors.
                        let has_current_ver = samples.iter().any(|s| {
                            s.key == "plugin.serverbox.sensors.probe_ver"
                                && s.ts_ms >= batch_ts
                                && matches!(
                                    s.value,
                                    metrics::MetricValue::Gauge(v) if v >= SENSORS_PROBE_VER
                                )
                        });
                        if has_current_ver {
                            let node = UiNode::hidden();
                            return serde_json::to_string(&node)
                                .map_err(|e| Error::Internal(e.to_string()));
                        }
                    } else {
                        let mut max_temp: Option<f64> = None;
                        let mut hottest_label: Option<String> = None;
                        let mut hottest_temp = f64::NEG_INFINITY;
                        for s in &samples {
                            if s.ts_ms < batch_ts {
                                continue;
                            }
                            let val = match s.value {
                                metrics::MetricValue::Gauge(v) => v,
                                _ => continue,
                            };
                            match s.key.as_str() {
                                "plugin.serverbox.sensors.max_temp" if val.is_finite() => {
                                    max_temp = Some(val);
                                }
                                "plugin.serverbox.sensors.temp" if val.is_finite() && val > hottest_temp => {
                                    hottest_temp = val;
                                    let chip = s
                                        .labels
                                        .iter()
                                        .find(|(k, _)| k == "chip")
                                        .map(|(_, v)| v.as_str())
                                        .unwrap_or("");
                                    let sensor = s
                                        .labels
                                        .iter()
                                        .find(|(k, _)| k == "sensor")
                                        .map(|(_, v)| v.as_str())
                                        .unwrap_or("");
                                    if !chip.is_empty() && !sensor.is_empty() {
                                        hottest_label = Some(format!("{chip} · {sensor}"));
                                    }
                                }
                                _ => {}
                            }
                        }
                        let node = build_card_node(
                chip_count,
                max_temp,
                hottest_label.as_deref(),
                current_lang(),
            );
                        return serde_json::to_string(&node)
                            .map_err(|e| Error::Internal(e.to_string()));
                    }
                }
            }

            let Ok(chips) = probe_live_chips() else {
                // Do not cache transient SSH/exec errors as chip_count = 0.
                return serde_json::to_string(&UiNode::hidden())
                    .map_err(|e| Error::Internal(e.to_string()));
            };
            let _ = publish_chips(&chips);
            let (chip_count, _, max_temp, hottest_label) = summarize(&chips);
            let node = build_card_node(
                chip_count,
                max_temp,
                hottest_label.as_deref(),
                current_lang(),
            );
            serde_json::to_string(&node).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    impl probes::Guest for SensorsPlugin {
        fn spec() -> Result<Vec<probes::ProbeDef>, Error> {
            Ok(vec![
                probes::ProbeDef {
                    id: "lm-sensors".into(),
                    os: vec![Os::Linux],
                    source: probes::ProbeSource::ExecCmd(model::LINUX_SENSORS_CMD.into()),
                    tier: probes::ProbeTier::Medium,
                    priority: 90,
                    dedup_key: Some("linux:lm-sensors".into()),
                    requires_root: false,
                    timeout_ms: 8000,
                },
                probes::ProbeDef {
                    id: "win-sensors".into(),
                    os: vec![Os::Windows],
                    source: probes::ProbeSource::ExecCmd(model::WINDOWS_SENSORS_CMD.into()),
                    tier: probes::ProbeTier::Medium,
                    priority: 90,
                    dedup_key: Some("windows:wmi-temp-probe".into()),
                    requires_root: false,
                    timeout_ms: 8000,
                },
            ])
        }

        fn parse(results: Vec<probes::ProbeResult>) -> Result<(), Error> {
            for item in results {
                let probes::ProbePayload::CmdOutput(out) = item.payload else {
                    continue;
                };
                if out.status != 0 {
                    continue;
                }
                let stdout = String::from_utf8_lossy(&out.stdout);
                let trimmed = stdout.trim_start_matches('\u{FEFF}').trim();
                let chips = match item.probe_id.as_str() {
                    "lm-sensors" => {
                        if trimmed.starts_with('{') || trimmed.starts_with('[') {
                            model::parse_windows_probes(trimmed)
                        } else {
                            model::parse_lm_sensors(&stdout)
                        }
                    }
                    "win-sensors" => model::parse_windows_probes(trimmed),
                    _ => continue,
                };
                publish_chips(&chips)?;
            }
            Ok(())
        }
    }

    export!(SensorsPlugin);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn spec_roundtrips_and_card_hides_when_absent() {
        let spec = build_spec(Lang::En);
        let encoded = spec.to_json().unwrap();
        let decoded: UiSpec = serde_json::from_str(&encoded).unwrap();
        assert_eq!(decoded, spec);

        assert_eq!(build_card_node(0, None, None, Lang::En), UiNode::hidden());
        assert_ne!(
            build_card_node(2, Some(54.0), Some("coretemp · Package id 0"), Lang::En),
            UiNode::hidden()
        );
        assert!(build_spec(Lang::Zh).to_json().unwrap().contains("最高传感器温度"));
        assert!(build_spec(Lang::ZhTw).to_json().unwrap().contains("最高感測器溫度"));
    }
}
