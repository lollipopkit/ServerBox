//! Cross-client reactive native UI plugin example.
//!
//! Demonstrates the standalone `sbm_plugin_sdk` (zero host crate dependencies):
//! - `sbm:app/ui` (`spec`, `action`, `card`): reactive Host-managed store
//!   (Riverpod / Svelte 5), 0ms local search/sort/tab switching, virtualized
//!   `DataTable`, modal sheets, confirm dialogs, sparse `patch` + `effects`,
//!   and compact server card.
//! - `api.ping` & `sbm:app/hooks`: AI Agent & typed lifecycle hooks.

wit_bindgen::generate!({
    path: ["../../wit", "wit"],
    world: "example:native-demo/native-demo",
    generate_all,
});

use exports::example::native_demo::api::Guest as ApiGuest;
use exports::sbm::app::commands::{CommandTarget, Guest as CommandsGuest};
use exports::sbm::app::guards::{Guest as GuardsGuest, GuardedAction, Verdict};
use exports::sbm::app::hooks::{DisconnectReason, ServerErrorKind};
use exports::sbm::app::ui::Guest as UiGuest;
use sbm::app::metrics;
use sbm::app::types::Error;
use sbm_plugin_sdk::{
    UiActionResult, UiActionSpec, UiChartSeries, UiConfirmSpec, UiDataColumn, UiDerived,
    UiDerivedOp, UiHeatCell, UiNode, UiOption, UiSheetSpec, UiSpec, UiTone,
};
use serde_json::{Value, json};

struct NativeDemo;

sbm_plugin_sdk::define_store!(mod kv, super::sbm::app::store, super::sbm::app::types::Error);
sbm_plugin_sdk::define_settings!(mod config, super::sbm::app::settings, super::sbm::app::types::Error);

const KEY_NOTE: &str = "note";
const KEY_COUNT: &str = "refresh_count";
const KEY_LAST_SERVER: &str = "last_server";
const KEY_LAST_EVENT: &str = "last_event";

fn read_count() -> u64 {
    kv::get_json::<u64>(KEY_COUNT).ok().flatten().unwrap_or(0)
}

fn read_string(key: &str, default: &str) -> String {
    kv::get_json::<String>(key).ok().flatten().unwrap_or_else(|| default.to_string())
}

fn read_status() -> (String, String, String, f64) {
    let mut host_name = "unknown".to_string();
    let mut uptime = "-".to_string();
    let mut cpu_num = 0.0;
    let mut cpu_seen = false;
    if let Ok(samples) = metrics::query_latest("core.") {
        for s in samples {
            match (s.key.as_str(), s.value) {
                ("core.host.name", metrics::MetricValue::Text(v)) if !v.is_empty() => host_name = v,
                ("core.host.uptime", metrics::MetricValue::Text(v)) if !v.is_empty() => uptime = v,
                ("core.cpu.total", metrics::MetricValue::Gauge(v)) => {
                    cpu_num = v;
                    cpu_seen = true;
                }
                _ => {}
            }
        }
    }
    let cpu = if cpu_seen { format!("{cpu_num:.1}%") } else { "-".into() };
    (host_name, uptime, cpu, cpu_num)
}

fn snapshot_rows(host_name: &str, uptime: &str, cpu_num: f64, last_server: &str, count: u64) -> Value {
    json!([
        { "id": "host", "name": "Host", "group": "system", "value": host_name, "load": (cpu_num / 100.0).clamp(0.0, 1.0) },
        { "id": "cpu", "name": "CPU Usage", "group": "perf", "value": format!("{cpu_num:.1}%"), "load": (cpu_num / 100.0).clamp(0.0, 1.0) },
        { "id": "uptime", "name": "Uptime", "group": "system", "value": uptime, "load": 0.25 },
        { "id": "hook", "name": "Last Hook Server", "group": "hook", "value": last_server, "load": 0.1 },
        { "id": "event", "name": "Last Hook Event", "group": "hook", "value": read_string(KEY_LAST_EVENT, "-"), "load": 0.1 },
        { "id": "refreshes", "name": "Refresh Count", "group": "perf", "value": count.to_string(), "load": ((count % 10) as f64) / 10.0 }
    ])
}

fn build_reactive_spec() -> Result<String, Error> {
    let (host_name, uptime, cpu, cpu_num) = read_status();
    let count = read_count();
    let note = read_string(KEY_NOTE, "");
    let last_server = read_string(KEY_LAST_SERVER, "-");
    let summary_title = config::text("summaryTitle")?.unwrap_or_default();
    let trend = if config::flag("showTrend")? {
        UiNode::sparkline_builder()
            .metric_key("core.cpu.total")
            .window_secs(config::number("trendMinutes")?.unwrap_or(5.0) as u32 * 60)
            .values(vec![14.0, 22.0, 19.5, 31.0, cpu_num.clamp(0.0, 100.0)])
            .tone(UiTone::Primary)
            .height(28.0)
            .label("CPU Trend")
            .build()
    } else {
        UiNode::divider()
    };

    let spec = UiSpec::new(UiNode::column(
        12.0,
        vec![
            UiNode::tabs(
                "tab",
                vec![
                    UiOption::new("overview", "Overview"),
                    UiOption::new("metrics", "Metrics"),
                ],
            )
            .selected("overview")
            .bind("tab")
            .build(),
            UiNode::row(
                8.0,
                vec![
                    UiNode::stat_bound("CPU", "cpu", Some(UiTone::Primary)),
                    UiNode::stat_bound("Refreshes", "count", Some(UiTone::Success)),
                    UiNode::stat_bound("Visible", "visibleCount", Some(UiTone::Info)),
                ],
            ),
            UiNode::cond("tab")
                .equals(json!("overview"))
                .then(vec![UiNode::card(
                    Some(summary_title.as_str()),
                    vec![
                        UiNode::kv_bound("Host", "hostName", true),
                        UiNode::kv_bound("Uptime", "uptime", true),
                        trend,
                        UiNode::divider(),
                        UiNode::input("note")
                            .label("Note")
                            .placeholder("Saved in plugin KV")
                            .bind("note")
                            .build(),
                        UiNode::row(
                            8.0,
                            vec![
                                UiNode::button("save", "Save")
                                    .icon("check")
                                    .primary(true)
                                    .action(UiActionSpec::remote("save").with_send_keys(["note"]))
                                    .build(),
                                UiNode::button("bump", "Refresh")
                                    .icon("refresh")
                                    .action(UiActionSpec::remote("bump"))
                                    .build(),
                            ],
                        ),
                    ],
                )])
                .otherwise(vec![UiNode::column(
                    10.0,
                    vec![
                        UiNode::time_series_chart_builder(vec![
                            UiChartSeries::metric("CPU", "core.cpu.total")
                                .with_tone(UiTone::Primary)
                                .with_fallback(vec![12.0, 18.5, 25.0, cpu_num.clamp(0.0, 100.0)]),
                        ])
                        .title("CPU Usage (%)")
                        .window_secs(300)
                        .unit("%")
                        .y_max(100.0)
                        .height(150.0)
                        .area_fill(true)
                        .build(),
                        UiNode::heat_grid_builder()
                            .title("Storage Utilization")
                            .cells(vec![
                                UiHeatCell::new("/", 0.42).with_display("42%"),
                                UiHeatCell::new("/var", 0.68).with_display("68%"),
                            ])
                            .metric_prefix("core.disk.usage")
                            .max_value(1.0)
                            .columns(3)
                            .build(),
                        UiNode::search_bar("search", "query", "Filter metrics (0ms local)"),
                        UiNode::data_table(
                            "metrics_table",
                            "visibleRows",
                            "id",
                            vec![
                                UiDataColumn::new("name", "Metric").flex(2).sortable(),
                                UiDataColumn::new("group", "Group").badge().hide_on_narrow(),
                                UiDataColumn::new("value", "Value").flex(2).monospace().sortable(),
                                UiDataColumn::new("load", "Load").progress().numeric().sortable(),
                            ],
                        )
                        .sort_key_bind("sortKey")
                        .sort_desc_bind("sortDesc")
                        .row_action(
                            UiActionSpec::open_sheet("metricDetail")
                                .with_from_row("selectedName", "name")
                                .with_from_row("selectedValue", "value")
                                .with_from_row("selectedGroup", "group"),
                        )
                        .empty_text("No matching metrics")
                        .build(),
                    ],
                )])
                .build(),
        ],
    ))
    .state("tab", "overview")
    .state("hostName", host_name.clone())
    .state("uptime", uptime.clone())
    .state("cpu", cpu)
    .state("count", count)
    .state("note", note)
    .state("query", "")
    .state("sortKey", "name")
    .state("sortDesc", false)
    .state("selectedName", "")
    .state("selectedValue", "")
    .state("selectedGroup", "")
    .state("rows", snapshot_rows(&host_name, &uptime, cpu_num, &last_server, count))
    .derived(
        UiDerived::new("visibleRows", "rows")
            .op(UiDerivedOp::search("query", ["name", "group", "value"]))
            .op(
                UiDerivedOp::sort()
                    .with_field_key("sortKey")
                    .with_desc_key("sortDesc"),
            ),
    )
    .derived(UiDerived::new("visibleCount", "visibleRows").op(UiDerivedOp::count()))
    .sheet(
        "metricDetail",
        UiSheetSpec::new(
            "Metric Detail",
            UiNode::column(
                8.0,
                vec![
                    UiNode::kv_bound("Metric", "selectedName", false),
                    UiNode::kv_bound("Group", "selectedGroup", false),
                    UiNode::kv_bound("Value", "selectedValue", true),
                ],
            ),
        )
        .submit(
            "Reset Counter",
            UiActionSpec::remote("reset").with_confirm(
                UiConfirmSpec::new("Reset counter?", "Reset refresh count back to 0?")
                    .confirm_label("Reset")
                    .destructive(true),
            ),
        )
        .destructive(true),
    )
    .refresh_action("bump");

    spec.to_json().map_err(|e| Error::Internal(e.to_string()))
}

fn handle_reactive_action(action_id: &str, payload: &str) -> Result<String, Error> {
    let parsed: Value = serde_json::from_str(payload).unwrap_or_else(|_| json!({}));
    let mut res = UiActionResult::new();
    match action_id {
        "save" => {
            let text = parsed.get("note").and_then(Value::as_str).unwrap_or("");
            kv::set_json(KEY_NOTE, &text)?;
            res = res.set("note", text).toast(UiTone::Success, "Note saved");
        }
        "bump" => {
            let next = read_count().saturating_add(1);
            kv::set_json(KEY_COUNT, &next)?;
            let (host_name, uptime, cpu, cpu_num) = read_status();
            let last_server = read_string(KEY_LAST_SERVER, "-");
            res = res
                .set("hostName", host_name.clone())
                .set("uptime", uptime.clone())
                .set("cpu", cpu)
                .set("count", next)
                .set("rows", snapshot_rows(&host_name, &uptime, cpu_num, &last_server, next));
        }
        "reset" => {
            kv::set_json(KEY_COUNT, &0u64)?;
            let (host_name, uptime, cpu, cpu_num) = read_status();
            let last_server = read_string(KEY_LAST_SERVER, "-");
            res = res
                .set("count", 0)
                .set("cpu", cpu)
                .set("rows", snapshot_rows(&host_name, &uptime, cpu_num, &last_server, 0))
                .close_sheet()
                .toast(UiTone::Info, "Counter reset");
        }
        _ => {}
    }
    res.to_json().map_err(|e| Error::Internal(e.to_string()))
}

fn build_card_tree() -> Result<String, Error> {
    let (_, uptime, cpu, _) = read_status();
    let count = read_count();
    let tree = UiNode::row(
        8.0,
        vec![
            UiNode::stat("CPU").value(cpu).tone(UiTone::Primary).build(),
            UiNode::stat("Uptime").value(uptime).tone(UiTone::Info).build(),
            UiNode::stat("Refreshes")
                .value(count.to_string())
                .tone(UiTone::Success)
                .build(),
        ],
    );
    serde_json::to_string(&tree).map_err(|e| Error::Internal(e.to_string()))
}

impl ApiGuest for NativeDemo {
    fn ping() -> Result<String, Error> {
        let (name, _, _, _) = read_status();
        Ok(format!("pong from {name} (refreshes: {})", read_count()))
    }
}

impl UiGuest for NativeDemo {
    fn spec() -> Result<String, Error> {
        build_reactive_spec()
    }

    fn action(action_id: String, payload: String) -> Result<String, Error> {
        handle_reactive_action(&action_id, &payload)
    }

    fn card() -> Result<String, Error> {
        build_card_tree()
    }
}

/// Keeps what it was told, for the UI to show.
fn told(server_id: Option<&str>, what: String) -> Result<(), Error> {
    if let Some(server_id) = server_id {
        kv::set_json(KEY_LAST_SERVER, &server_id)?;
    }
    kv::set_json(KEY_LAST_EVENT, &what)
}

impl CommandsGuest for NativeDemo {
    fn run(command: String, _server_id: Option<String>, target: CommandTarget, args: String) -> Result<Option<String>, Error> {
        let note = match (command.as_str(), target) {
            ("note", _) => {
                let args: Value = serde_json::from_str(&args).map_err(|e| Error::InvalidArgument(e.to_string()))?;
                args["text"].as_str().unwrap_or_default().to_string()
            }
            ("note_this", CommandTarget::File(file)) => file.path,
            ("note_this", CommandTarget::Container(container)) => container.name,
            ("note_this", CommandTarget::Process(process)) => format!("{} ({})", process.name, process.pid),
            ("clear", _) => {
                kv::delete(KEY_NOTE)?;
                return Ok(None);
            }
            _ => return Err(Error::NotFound(command)),
        };
        kv::set_json(KEY_NOTE, &note)?;
        Ok(Some(format!("Noted: {note}")))
    }
}

impl GuardsGuest for NativeDemo {
    /// What the note names stays: a container by its name, a file by its path.
    fn check(_server_id: String, action: GuardedAction) -> Result<Verdict, Error> {
        let note = read_string(KEY_NOTE, "");
        let noted = !note.is_empty()
            && match action {
                GuardedAction::Container(c) => c.action == "remove" && c.target == note,
                GuardedAction::FileDelete(paths) => paths.contains(&note),
                GuardedAction::Power(_) | GuardedAction::Stack(_) => false,
            };
        Ok(if noted { Verdict::Deny("it is in the note".into()) } else { Verdict::Allow })
    }
}

sbm_plugin_sdk::define_hooks!(NativeDemo, exports::sbm::app::hooks, {
    ServerConnected(ev) => told(Some(&ev.server_id), format!("connected over {}", ev.transport)),
    ServerDisconnected(ev) => {
        let why = match ev.reason {
            DisconnectReason::Closed => "closed",
            DisconnectReason::Edited => "edited",
            DisconnectReason::Failed => "failed",
        };
        told(Some(&ev.server_id), format!("disconnected: {why}"))
    },
    ServerError(ev) => {
        let what = match ev.kind {
            ServerErrorKind::Unreachable => "unreachable",
            ServerErrorKind::Authentication => "authentication",
            ServerErrorKind::Verification => "verification",
            ServerErrorKind::Interaction => "interaction",
            ServerErrorKind::Configuration => "configuration",
            ServerErrorKind::Status => "status",
        };
        told(Some(&ev.server_id), format!("error: {what}"))
    },
    ServerAdded(ev) => told(Some(&ev.server_id), "added".into()),
    ServerRemoved(ev) => told(Some(&ev.server_id), "removed".into()),
    // Subscribed without requesting the `events` permission in manifest.json so
    // E2E tests verify host permission enforcement rather than subscription filtering.
    SessionOpened(ev) => told(ev.server_id.as_deref(), "session opened".into()),
    AppForeground => told(None, "app in front".into()),
    AppBackground => told(None, "app left".into()),
    PluginEnabled(ev) => told(None, format!("enabled {}", ev.version)),
    PluginUpdated(ev) => {
        told(None, format!("updated from {} to {}", ev.previous.unwrap_or_default(), ev.version))
    },
    PluginDisabling(ev) => told(None, format!("disabling {}", ev.version)),
    SettingsChanged(ev) => {
        let token = config::text("token")?.map_or(0, |t| t.chars().count());
        told(None, format!("settings: {}; a token of {token}", ev.keys.join(", ")))
    },
});

export!(NativeDemo);
