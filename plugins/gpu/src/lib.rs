//! Standalone `serverbox.gpu` plugin for ServerBox App & Monitor.
//!
//! Zero host crate dependencies (`sbm_parser` is NOT imported) and zero `regex`
//! dependency. Exports:
//! - `probes.spec` / `probes.parse`: Medium-tier NVIDIA, AMD, and Intel GPU
//!   probes publishing `plugin.serverbox.gpu.*` metrics (persisted in per-plugin store
//!   on Monitor; live-only on SSH).
//! - `ui.card`: Compact GPU utilization & temperature summary card with
//!   sparkline; automatically returns `UiNode::Hidden` when the host has no GPUs.
//! - `ui.spec` / `ui.action`: Reactive GPU detail page with history charts,
//!   vendor filters, GPU list, and per-GPU detail/process inspector sheet.

pub mod model;

use model::GpuItem;
#[cfg(target_arch = "wasm32")]
use model::summarize;
use sbm_plugin_sdk::{
    UiActionResult, UiActionSpec, UiChartSeries, UiDerived, UiDerivedOp, UiHeaderAction, UiNode,
    UiOption, UiSheetSpec, UiSpec, UiTone,
    i18n::{Lang, pick_zh_tw},
};
use serde_json::{Value, json};

const MAX_UI_GPUS: usize = 64;
const MAX_UI_PROCS: usize = 64;
#[cfg(target_arch = "wasm32")]
const MAX_METRIC_GPUS: usize = 16;
#[cfg(target_arch = "wasm32")]
const MAX_LABEL_BYTES: usize = 64;

fn patch_from(obj: Value) -> UiActionResult {
    UiActionResult::from_object(obj)
}

pub use sbm_plugin_sdk::text::truncate_utf8;

pub fn build_spec(lang: Lang) -> UiSpec {
    let root = UiNode::column(
        10.0,
        vec![
            UiNode::time_series_chart_builder(vec![
                UiChartSeries::metric(
                    pick_zh_tw(lang, "Peak Load", "峰值负载", "峰值負載"),
                    "plugin.serverbox.gpu.max_util",
                )
                .with_tone(UiTone::Info),
            ])
            .title(pick_zh_tw(lang, "GPU Utilization", "GPU 利用率", "GPU 使用率"))
            .window_secs(3600)
            .unit("%")
            .y_max(100.0)
            .height(150.0)
            .build(),
            UiNode::time_series_chart_builder(vec![
                UiChartSeries::metric(
                    pick_zh_tw(lang, "Peak Temp", "最高温度", "最高溫度"),
                    "plugin.serverbox.gpu.max_temp",
                )
                .with_tone(UiTone::Warning),
            ])
            .title(pick_zh_tw(lang, "GPU Temperature", "GPU 温度", "GPU 溫度"))
            .window_secs(3600)
            .unit("°C")
            .height(140.0)
            .build(),
            UiNode::search_bar(
                "gpu_search",
                "query",
                pick_zh_tw(
                    lang,
                    "Filter GPUs by name, vendor, or PCI id...",
                    "按名称、厂商或 PCI ID 筛选 GPU...",
                    "依名稱、廠商或 PCI ID 篩選 GPU...",
                ),
            ),
            UiNode::chip_group(
                "gpu_vendor",
                vec![
                    UiOption::new("all", pick_zh_tw(lang, "All", "全部", "全部")),
                    UiOption::new("nvidia", "NVIDIA"),
                    UiOption::new("amd", "AMD"),
                    UiOption::new("intel", "Intel"),
                ],
            )
            .selected(["all"])
            .bind("vendorFilter")
            .build(),
            UiNode::section_header_bound(
                pick_zh_tw(lang, "Accelerators", "加速器", "加速器"),
                "filteredCount",
            ),
            UiNode::item_list("gpu_list", "filteredRows", "id", "title")
                .subtitle_field("subtitle")
                .subtitle_monospace(true)
                .badge_field("badge")
                .tag_field("tag")
                .meta_field("meta")
                .row_action(
                    UiActionSpec::remote("inspect_gpu")
                        .with_from_row("id", "id")
                        .with_send_keys(["rawGpusJson"]),
                )
                .empty_text(pick_zh_tw(
                    lang,
                    "No GPUs detected on this host",
                    "此主机未检测到 GPU",
                    "此主機未偵測到 GPU",
                ))
                .empty_icon("memory")
                .build(),
        ],
    );

    let inspect_sheet = UiSheetSpec::new(
        pick_zh_tw(lang, "GPU Details", "GPU 详情", "GPU 詳情"),
        UiNode::column(
            8.0,
            vec![
                UiNode::text_bound("sheetTitle").style("title").build(),
                UiNode::item_list("gpu_facts", "sheetFacts", "id", "k")
                    .badge_field("v")
                    .empty_text(pick_zh_tw(
                        lang,
                        "No telemetry available",
                        "暂无遥测数据",
                        "暫無遙測資料",
                    ))
                    .build(),
                UiNode::section_header_bound(
                    pick_zh_tw(lang, "GPU Processes", "GPU 进程", "GPU 處理程序"),
                    "sheetProcCount",
                ),
                UiNode::item_list("gpu_procs", "sheetProcs", "id", "title")
                    .subtitle_field("subtitle")
                    .subtitle_monospace(true)
                    .badge_field("badge")
                    .empty_text(pick_zh_tw(
                        lang,
                        "No active GPU processes",
                        "暂无活跃 GPU 进程",
                        "暫無作用中 GPU 處理程序",
                    ))
                    .build(),
            ],
        ),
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
        .state("vendorFilter", json!("all"))
        .state("rows", json!([]))
        .state("rawGpusJson", json!("[]"))
        .state("sheetTitle", json!(""))
        .state("sheetFacts", json!([]))
        .state("sheetProcs", json!([]))
        .state("sheetProcCount", json!("0"))
        .sheet("gpu_detail", inspect_sheet)
        .derived(
            UiDerived::new("filteredRows", "rows")
                .op(
                    UiDerivedOp::filter_eq("vendor")
                        .with_value_key("vendorFilter")
                        .with_ignore_values(["all"]),
                )
                .op(UiDerivedOp::search(
                    "query",
                    ["title", "subtitle", "tag", "vendor"],
                )),
        )
        .derived(UiDerived::new("filteredCount", "filteredRows").op(UiDerivedOp::count()))
}

pub fn gpu_tone(util: Option<f64>, temp: Option<i64>) -> UiTone {
    if temp.is_some_and(|t| t >= 85) || util.is_some_and(|u| u >= 95.0) {
        UiTone::Danger
    } else if temp.is_some_and(|t| t >= 75) || util.is_some_and(|u| u >= 80.0) {
        UiTone::Warning
    } else {
        UiTone::Success
    }
}

pub fn build_rows(gpus: &[GpuItem], lang: Lang) -> Vec<Value> {
    let fan_label = pick_zh_tw(lang, "Fan", "风扇", "風扇");
    gpus.iter()
        .take(MAX_UI_GPUS)
        .map(|g| {
            let mut parts = Vec::new();
            if let Some(m) = &g.memory {
                parts.push(format!("VRAM {} / {} {}", m.used, m.total, m.unit));
            }
            if let Some(p) = &g.power {
                parts.push(p.clone());
            }
            if let Some(f) = g.fan_speed {
                let unit = if g.vendor == "nvidia" { "%" } else { " RPM" };
                parts.push(format!("{fan_label} {f}{unit}"));
            }
            if let Some(c) = g.clock_speed {
                parts.push(format!("{c} MHz"));
            }
            let badge = match (g.utilization, g.temperature) {
                (Some(u), Some(t)) => format!("{u:.0}% · {t}°C"),
                (Some(u), None) => format!("{u:.0}%"),
                (None, Some(t)) => format!("{t}°C"),
                (None, None) => g.vendor.to_uppercase(),
            };
            json!({
                "id": truncate_utf8(&g.id, 64),
                "title": truncate_utf8(&g.name, 96),
                "subtitle": truncate_utf8(&parts.join(" · "), 160),
                "badge": truncate_utf8(&badge, 48),
                "tag": truncate_utf8(&g.vendor.to_uppercase(), 16),
                "meta": truncate_utf8(&g.id, 48),
                "vendor": g.vendor.to_ascii_lowercase(),
            })
        })
        .collect()
}

pub fn build_refresh_patch(gpus: &[GpuItem], lang: Lang) -> UiActionResult {
    let bounded: Vec<GpuItem> = gpus
        .iter()
        .take(MAX_UI_GPUS)
        .map(|g| {
            let mut item = g.clone();
            if let Some(mem) = &mut item.memory
                && mem.processes.len() > MAX_UI_PROCS
            {
                mem.processes.truncate(MAX_UI_PROCS);
            }
            item
        })
        .collect();
    let raw_json = serde_json::to_string(&bounded).unwrap_or_else(|_| "[]".into());
    patch_from(json!({
        "rows": build_rows(&bounded, lang),
        "rawGpusJson": raw_json,
    }))
}

pub fn build_inspect_patch(payload: &Value, lang: Lang) -> UiActionResult {
    let target_id = payload
        .get("id")
        .and_then(Value::as_str)
        .or_else(|| {
            payload
                .get("item")
                .and_then(|i| i.get("id"))
                .and_then(Value::as_str)
        })
        .unwrap_or("");
    let gpus: Vec<GpuItem> = payload
        .get("rawGpusJson")
        .and_then(Value::as_str)
        .or_else(|| {
            payload
                .get("state")
                .and_then(|s| s.get("rawGpusJson"))
                .and_then(Value::as_str)
        })
        .and_then(|raw| serde_json::from_str(raw).ok())
        .unwrap_or_default();
    let gpu = if target_id.is_empty() {
        gpus.first()
    } else {
        gpus.iter()
            .find(|g| g.id == target_id || truncate_utf8(&g.id, 64) == target_id)
    };
    let Some(gpu) = gpu else {
        return UiActionResult::new().toast(
            UiTone::Warning,
            pick_zh_tw(
                lang,
                "Selected GPU is no longer available.",
                "所选 GPU 已不可用。",
                "所選 GPU 已無法使用。",
            ),
        );
    };
    let mut facts = Vec::new();
    let mut push_fact = |idx: usize, k: &str, v: String| {
        facts.push(json!({
            "id": format!("f{idx}"),
            "k": k,
            "v": truncate_utf8(&v, 96),
        }));
    };
    push_fact(
        0,
        pick_zh_tw(lang, "Vendor", "厂商", "廠商"),
        gpu.vendor.to_uppercase(),
    );
    push_fact(1, "ID", gpu.id.clone());
    if let Some(u) = gpu.utilization {
        push_fact(
            2,
            pick_zh_tw(lang, "Utilization", "利用率", "使用率"),
            format!("{u:.1}%"),
        );
    }
    if let Some(t) = gpu.temperature {
        push_fact(
            3,
            pick_zh_tw(lang, "Temperature", "温度", "溫度"),
            format!("{t}°C"),
        );
    }
    if let Some(m) = &gpu.memory {
        push_fact(
            4,
            pick_zh_tw(lang, "Memory", "显存", "顯示記憶體"),
            format!("{} / {} {}", m.used, m.total, m.unit),
        );
    }
    if let Some(p) = &gpu.power {
        push_fact(5, pick_zh_tw(lang, "Power", "功耗", "功耗"), p.clone());
    }
    if let Some(f) = gpu.fan_speed {
        let unit = if gpu.vendor == "nvidia" { "%" } else { " RPM" };
        push_fact(6, pick_zh_tw(lang, "Fan", "风扇", "風扇"), format!("{f}{unit}"));
    }
    if let Some(c) = gpu.clock_speed {
        push_fact(7, pick_zh_tw(lang, "Clock", "频率", "時脈"), format!("{c} MHz"));
    }

    let procs: Vec<Value> = gpu
        .memory
        .as_ref()
        .map(|m| {
            m.processes
                .iter()
                .take(MAX_UI_PROCS)
                .enumerate()
                .map(|(i, p)| {
                    let title = if p.name.is_empty() {
                        format!("PID {}", p.pid)
                    } else {
                        p.name.clone()
                    };
                    let subtitle = if p.name.is_empty() {
                        String::new()
                    } else {
                        format!("PID {}", p.pid)
                    };
                    let badge = if p.memory > 0 {
                        format!("{} {}", p.memory, m.unit)
                    } else {
                        "--".into()
                    };
                    json!({
                        "id": format!("p{i}:{}", p.pid),
                        "title": truncate_utf8(&title, 96),
                        "subtitle": subtitle,
                        "badge": badge,
                    })
                })
                .collect()
        })
        .unwrap_or_default();

    patch_from(json!({
        "sheetTitle": truncate_utf8(&gpu.name, 96),
        "sheetFacts": facts,
        "sheetProcCount": procs.len().to_string(),
        "sheetProcs": procs,
    }))
    .open_sheet("gpu_detail")
}

pub fn build_card_node(
    count: usize,
    max_util: Option<f64>,
    max_temp: Option<f64>,
    vram_pct: Option<f64>,
    lang: Lang,
) -> UiNode {
    if count == 0 {
        return UiNode::hidden();
    }
    let mut row = Vec::new();
    if let Some(u) = max_util.filter(|v| v.is_finite()) {
        row.push(
            UiNode::badge(format!("{u:.0}%"))
                .icon("memory")
                .tone(gpu_tone(Some(u), max_temp.map(|t| t.round() as i64)))
                .build(),
        );
    }
    if let Some(t) = max_temp.filter(|v| v.is_finite()) {
        row.push(
            UiNode::badge(format!("{t:.0}°C"))
                .icon("thermostat")
                .tone(gpu_tone(None, Some(t.round() as i64)))
                .build(),
        );
    }
    let mut caption = match (count, lang) {
        (1, Lang::Zh) => "1 张 GPU".to_string(),
        (1, Lang::ZhTw) => "1 張 GPU".to_string(),
        (1, _) => "1 GPU".to_string(),
        (n, Lang::Zh) => format!("{n} 张 GPU"),
        (n, Lang::ZhTw) => format!("{n} 張 GPU"),
        (n, _) => format!("{n} GPUs"),
    };
    if let Some(vp) = vram_pct.filter(|v| v.is_finite()) {
        caption.push_str(&format!(" · VRAM {vp:.0}%"));
    }
    row.push(UiNode::text(caption).style("caption").build());
    UiNode::column(
        6.0,
        vec![
            UiNode::row(8.0, row),
            UiNode::sparkline_builder()
                .label(pick_zh_tw(lang, "Load", "负载", "負載"))
                .metric_key("plugin.serverbox.gpu.max_util")
                .window_secs(300)
                .tone(gpu_tone(max_util, max_temp.map(|t| t.round() as i64)))
                .height(28.0)
                .build(),
        ],
    )
}

#[cfg(target_arch = "wasm32")]
mod guest {
    use super::*;

    wit_bindgen::generate!({
        world: "serverbox:gpu/gpu@0.1.0",
        path: ["../../crates/sbm_app_runtime/wit", "wit"],
        generate_all,
    });

    use exports::serverbox::gpu::api;
    use exports::sbm::app::{probes, ui};
    use sbm::app::{metrics, shell};
    use sbm::app::types::{Error, Os};

    struct GpuPlugin;

    fn probe_live_gpus() -> Result<Vec<GpuItem>, Error> {
        let out = shell::exec(model::LIVE_GPU_CMD, None)?;
        let stdout = String::from_utf8_lossy(&out.stdout);
        if stdout.contains("__SBM_NV_BEGIN__") {
            return Ok(model::parse_combined_live(&stdout));
        }
        // Fallback for native Windows hosts (`cmd.exe` rejects POSIX syntax).
        let win_out = shell::exec(model::WINDOWS_LIVE_GPU_CMD, None)?;
        let win_stdout = String::from_utf8_lossy(&win_out.stdout);
        if !win_stdout.contains("__SBM_NV_BEGIN__") {
            return Err(Error::Internal("gpu live probe failed".into()));
        }
        Ok(model::parse_combined_live(&win_stdout))
    }

    fn publish_gpus(gpus: &[GpuItem]) -> Result<(), Error> {
        let (count, max_util, max_temp, vram_pct) = summarize(gpus);
        let mut samples = Vec::new();
        samples.push(metrics::MetricSample {
            key: "plugin.serverbox.gpu.count".into(),
            labels: Vec::new(),
            value: metrics::MetricValue::Gauge(count as f64),
            ts_ms: 0,
            unit: None,
        });
        if let Some(u) = max_util {
            samples.push(metrics::MetricSample {
                key: "plugin.serverbox.gpu.max_util".into(),
                labels: Vec::new(),
                value: metrics::MetricValue::Gauge(u),
                ts_ms: 0,
                unit: Some("%".into()),
            });
        }
        if let Some(t) = max_temp {
            samples.push(metrics::MetricSample {
                key: "plugin.serverbox.gpu.max_temp".into(),
                labels: Vec::new(),
                value: metrics::MetricValue::Gauge(t),
                ts_ms: 0,
                unit: Some("°C".into()),
            });
        }
        if let Some(vp) = vram_pct {
            samples.push(metrics::MetricSample {
                key: "plugin.serverbox.gpu.vram_used_pct".into(),
                labels: Vec::new(),
                value: metrics::MetricValue::Gauge(vp),
                ts_ms: 0,
                unit: Some("%".into()),
            });
        }
        for gpu in gpus.iter().take(MAX_METRIC_GPUS) {
            let gid = truncate_utf8(&gpu.id, MAX_LABEL_BYTES);
            if let Some(u) = gpu.utilization.filter(|v| v.is_finite()) {
                samples.push(metrics::MetricSample {
                    key: "plugin.serverbox.gpu.util".into(),
                    labels: vec![("gpu".into(), gid.clone())],
                    value: metrics::MetricValue::Gauge(u),
                    ts_ms: 0,
                    unit: Some("%".into()),
                });
            }
            if let Some(t) = gpu.temperature {
                samples.push(metrics::MetricSample {
                    key: "plugin.serverbox.gpu.temp".into(),
                    labels: vec![("gpu".into(), gid.clone())],
                    value: metrics::MetricValue::Gauge(t as f64),
                    ts_ms: 0,
                    unit: Some("°C".into()),
                });
            }
            if let Some(w) = gpu.power.as_deref().and_then(model::power_draw_watts) {
                samples.push(metrics::MetricSample {
                    key: "plugin.serverbox.gpu.power_w".into(),
                    labels: vec![("gpu".into(), gid)],
                    value: metrics::MetricValue::Gauge(w),
                    ts_ms: 0,
                    unit: Some("W".into()),
                });
            }
        }
        metrics::publish(&samples)
    }

    impl api::Guest for GpuPlugin {
        fn get_gpus() -> Result<String, Error> {
            let gpus = probe_live_gpus()?;
            let _ = publish_gpus(&gpus);
            serde_json::to_string(&gpus).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    impl ui::Guest for GpuPlugin {
        fn spec() -> Result<String, Error> {
            build_spec(Lang::from_tag(&sbm::app::host::locale()))
                .to_json()
                .map_err(|e| Error::Internal(e.to_string()))
        }

        fn action(action_id: String, payload_json: String) -> Result<String, Error> {
            let lang = Lang::from_tag(&sbm::app::host::locale());
            let payload: Value =
                serde_json::from_str(&payload_json).unwrap_or(Value::Object(Default::default()));
            let res = match action_id.as_str() {
                "refresh" => {
                    let gpus = probe_live_gpus()?;
                    let _ = publish_gpus(&gpus);
                    build_refresh_patch(&gpus, lang)
                }
                "inspect_gpu" => build_inspect_patch(&payload, lang),
                _ => UiActionResult::new(),
            };
            res.to_json().map_err(|e| Error::Internal(e.to_string()))
        }

        fn card() -> Result<String, Error> {
            if let Ok(samples) = metrics::query_latest("plugin.serverbox.gpu.") {
                let count_sample = samples.iter().find_map(|s| {
                    if s.key == "plugin.serverbox.gpu.count"
                        && let metrics::MetricValue::Gauge(v) = s.value
                    {
                        Some((v.max(0.0).round() as usize, s.ts_ms))
                    } else {
                        None
                    }
                });
                if let Some((count, batch_ts)) = count_sample {
                    if count == 0 {
                        return serde_json::to_string(&UiNode::hidden())
                            .map_err(|e| Error::Internal(e.to_string()));
                    }
                    let mut max_util: Option<f64> = None;
                    let mut max_temp: Option<f64> = None;
                    let mut vram_pct: Option<f64> = None;
                    for s in &samples {
                        if s.ts_ms < batch_ts {
                            continue;
                        }
                        let metrics::MetricValue::Gauge(v) = s.value else {
                            continue;
                        };
                        if !v.is_finite() {
                            continue;
                        }
                        match s.key.as_str() {
                            "plugin.serverbox.gpu.max_util" => max_util = Some(v),
                            "plugin.serverbox.gpu.max_temp" => max_temp = Some(v),
                            "plugin.serverbox.gpu.vram_used_pct" => vram_pct = Some(v),
                            _ => {}
                        }
                    }
                    let node = build_card_node(
                count,
                max_util,
                max_temp,
                vram_pct,
                Lang::from_tag(&sbm::app::host::locale()),
            );
                    return serde_json::to_string(&node)
                        .map_err(|e| Error::Internal(e.to_string()));
                }
            }

            let Ok(gpus) = probe_live_gpus() else {
                return serde_json::to_string(&UiNode::hidden())
                    .map_err(|e| Error::Internal(e.to_string()));
            };
            let _ = publish_gpus(&gpus);
            let (count, max_util, max_temp, vram_pct) = summarize(&gpus);
            let node = build_card_node(
                count,
                max_util,
                max_temp,
                vram_pct,
                Lang::from_tag(&sbm::app::host::locale()),
            );
            serde_json::to_string(&node).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    impl probes::Guest for GpuPlugin {
        fn spec() -> Result<Vec<probes::ProbeDef>, Error> {
            Ok(vec![
                probes::ProbeDef {
                    id: "nvidia-linux".into(),
                    os: vec![Os::Linux],
                    source: probes::ProbeSource::ExecCmd(model::LINUX_NVIDIA_CMD.into()),
                    tier: probes::ProbeTier::Medium,
                    priority: 95,
                    dedup_key: Some("linux:nvidia-smi".into()),
                    requires_root: false,
                    timeout_ms: 4000,
                },
                probes::ProbeDef {
                    id: "drm-linux".into(),
                    os: vec![Os::Linux],
                    source: probes::ProbeSource::ExecCmd(model::LINUX_DRM_CMD.into()),
                    tier: probes::ProbeTier::Medium,
                    priority: 90,
                    dedup_key: Some("linux:drm-gpu".into()),
                    requires_root: false,
                    timeout_ms: 5000,
                },
                probes::ProbeDef {
                    id: "nvidia-win".into(),
                    os: vec![Os::Windows],
                    source: probes::ProbeSource::ExecCmd(model::WINDOWS_NVIDIA_CMD.into()),
                    tier: probes::ProbeTier::Medium,
                    priority: 95,
                    dedup_key: Some("windows:nvidia-smi".into()),
                    requires_root: false,
                    timeout_ms: 5000,
                },
                probes::ProbeDef {
                    id: "amd-win".into(),
                    os: vec![Os::Windows],
                    source: probes::ProbeSource::ExecCmd(model::WINDOWS_AMD_CMD.into()),
                    tier: probes::ProbeTier::Medium,
                    priority: 90,
                    dedup_key: Some("windows:amd-smi".into()),
                    requires_root: false,
                    timeout_ms: 5000,
                },
            ])
        }

        fn parse(results: Vec<probes::ProbeResult>) -> Result<(), Error> {
            let mut gpus = Vec::new();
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
                        match item.probe_id.as_str() {
                            "nvidia-linux" | "nvidia-win" => {
                                gpus.extend(model::parse_nvidia_xml(&stdout));
                            }
                            "drm-linux" => gpus.extend(model::parse_linux_drm(&stdout)),
                            "amd-win" => gpus.extend(model::parse_amd_json(&stdout)),
                            _ => {}
                        }
                    }
                    probes::ProbePayload::Failed(_) => saw_failed = true,
                    probes::ProbePayload::Files(_) => {}
                }
            }
            // Publish partial GPU metrics when at least one probe succeeded and
            // returned GPUs, but avoid overwriting `gpu.count = 0` when another
            // probe failed transiently.
            if !saw_ok || (gpus.is_empty() && saw_failed) {
                return Ok(());
            }
            publish_gpus(&gpus)
        }
    }

    export!(GpuPlugin);
}

#[cfg(test)]
mod tests {
    use super::*;
    use sbm_plugin_sdk::UiEffect;

    #[test]
    fn spec_roundtrips_and_card_hides_when_absent() {
        let json_str = build_spec(Lang::En).to_json().expect("spec json");
        let parsed: Value = serde_json::from_str(&json_str).expect("valid json");
        assert_eq!(parsed["initAction"], "refresh");
        assert_eq!(build_card_node(0, Some(90.0), Some(70.0), None, Lang::En), UiNode::hidden());
        assert_ne!(build_card_node(1, Some(45.0), Some(60.0), Some(30.0), Lang::En), UiNode::hidden());
        assert!(build_spec(Lang::Zh).to_json().expect("zh spec").contains("GPU 利用率"));
        assert!(build_spec(Lang::ZhTw).to_json().expect("zh-tw spec").contains("GPU 使用率"));
    }

    #[test]
    fn inspect_gpu_reads_top_level_payload_and_opens_sheet() {
        let gpus = vec![GpuItem {
            id: "0000:01:00.0".into(),
            vendor: "nvidia".into(),
            name: "RTX 4090".into(),
            utilization: Some(50.0),
            temperature: Some(62),
            power: Some("220 W".into()),
            memory: None,
            fan_speed: Some(40),
            clock_speed: Some(2100),
        }];
        let refresh = build_refresh_patch(&gpus, Lang::En);
        let raw_json = refresh.patch.get("rawGpusJson").unwrap().clone();
        let inspect = build_inspect_patch(
            &json!({
                "id": "0000:01:00.0",
                "rawGpusJson": raw_json,
            }),
            Lang::En,
        );
        assert_eq!(
            inspect.patch.get("sheetTitle").and_then(Value::as_str),
            Some("RTX 4090")
        );
        assert!(inspect
            .effects
            .iter()
            .any(|e| matches!(e, UiEffect::OpenSheet { sheet, .. } if sheet == "gpu_detail")));

        let missing = build_inspect_patch(
            &json!({
                "id": "missing:99",
                "rawGpusJson": raw_json,
            }),
            Lang::En,
        );
        assert!(!missing
            .effects
            .iter()
            .any(|e| matches!(e, UiEffect::OpenSheet { .. })));
        assert!(missing
            .effects
            .iter()
            .any(|e| matches!(e, UiEffect::Toast { message, .. } if message.contains("no longer available"))));
    }
}
