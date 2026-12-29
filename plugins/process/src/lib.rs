//! Standalone `serverbox.process` plugin for ServerBox App & Monitor.
//!
//! Zero host crate dependencies (`sbm_parser` is NOT imported) and zero `regex`
//! dependency: Linux (procps/BusyBox) and macOS/BSD process probing, I/O rate
//! diffing via `sbm:app/store`, PID-reuse-safe signaling (`pidfd_send_signal` +
//! POSIX fallback), and reactive UI live entirely inside this `wasm32-wasip2`
//! plugin.

mod l10n {
    sbm_plugin_sdk::define_l10n!("l10n.toml");
}
pub mod model;

use l10n::L10n;
use model::{Proc, ProcessTable, format_bytes, format_kib, stat_description_localized};
#[cfg(target_arch = "wasm32")]
use sbm_plugin_sdk::UiTone;
use sbm_plugin_sdk::{
    UiActionResult, UiActionSpec, UiConfirmSpec, UiDerived, UiDerivedOp, UiHeaderAction,
    UiItemMenuAction, UiNode, UiOption, UiSheetSpec, UiSortOption, UiSpec, i18n::Lang,
};
use serde_json::{Value, json};

/// How much of the table a refresh carries: the host takes 2000 rows and 2 MiB,
/// and it is sent every few seconds.
const MAX_ITEMS_IN_UI: usize = 1000;
const MAX_ROWS_BYTES: usize = 1024 * 1024;
const MAX_CMD_BYTES: usize = 512;

use sbm_plugin_sdk::text::truncate_utf8_ellipsis as truncate_str;

fn patch_from(obj: Value) -> UiActionResult {
    UiActionResult::from_object(obj)
}

pub fn build_spec(lang: Lang) -> UiSpec {
    let t = L10n(lang);
    let c = t.common();
    let root = UiNode::column(
        10.0,
        vec![
            UiNode::grid(
                3,
                8.0,
                vec![
                    UiNode::stat(t.processes())
                        .value_key("totalCountText")
                        .delta_key("runningDeltaText")
                        .build(),
                    UiNode::stat(t.load())
                        .value_key("loadText")
                        .delta_key("loadDeltaText")
                        .build(),
                    UiNode::stat(t.top_cpu())
                        .value_key("topCpuText")
                        .delta_key("topCpuName")
                        .build(),
                ],
            ),
            UiNode::row(
                8.0,
                vec![
                    UiNode::search_bar("proc_search", "query", t.filter_placeholder()),
                    UiNode::sort(
                        "proc_sort",
                        vec![
                            UiSortOption::desc("cpu", "CPU"),
                            UiSortOption::desc("mem", "MEM"),
                            UiSortOption::desc("rss", "RSS"),
                            UiSortOption::desc("readSpeed", t.sort_read_speed()),
                            UiSortOption::desc("writeSpeed", t.sort_write_speed()),
                            UiSortOption::asc("pid", "PID"),
                            UiSortOption::asc("user", c.user()),
                            UiSortOption::asc("name", c.name()),
                        ],
                    )
                    .bind("sortField")
                    .desc_bind("sortDesc")
                    .value("cpu")
                    .descending(true)
                    .build(),
                ],
            ),
            UiNode::chip_group(
                "proc_filter",
                vec![
                    UiOption::new("user", c.user()),
                    UiOption::new("all", t.filter_all_kernel()),
                ],
            )
            .selected(["user"])
            .bind("kindFilter")
            .build(),
            UiNode::section_header_bound(t.processes(), "filteredCount"),
            UiNode::item_list("proc_list", "filteredProcs", "key", "title")
                .subtitle_field("command")
                .subtitle_monospace(true)
                .badge_field("cpuBadge")
                .tag_field("memTag")
                .meta_field("meta")
                .row_action(
                    UiActionSpec::open_sheet("proc_detail")
                        .with_from_row("selPid", "pid")
                        .with_from_row("selStartId", "startId")
                        .with_from_row("selTitle", "title")
                        .with_from_row("selCommand", "command")
                        .with_from_row("selDetail", "detail"),
                )
                .menu_actions(vec![
                    UiItemMenuAction::new(
                        t.action_inspect(),
                        UiActionSpec::open_sheet("proc_detail")
                            .with_from_row("selPid", "pid")
                            .with_from_row("selStartId", "startId")
                            .with_from_row("selTitle", "title")
                            .with_from_row("selCommand", "command")
                            .with_from_row("selDetail", "detail"),
                    )
                    .icon("visibility"),
                    UiItemMenuAction::new(
                        t.action_stop_sigterm(),
                        UiActionSpec::remote("signal")
                            .with_arg("sig", "term")
                            .with_from_row("pid", "pid")
                            .with_from_row("startId", "startId")
                            .with_send_keys(["os"])
                            .with_confirm(
                                UiConfirmSpec::new(
                                    t.confirm_stop_title(),
                                    t.confirm_stop_message_elevated(),
                                )
                                .confirm_label(c.stop())
                                .destructive(true),
                            ),
                    )
                    .icon("stop")
                    .destructive(true),
                    UiItemMenuAction::new(
                        t.action_force_kill_sigkill(),
                        UiActionSpec::remote("signal")
                            .with_arg("sig", "kill")
                            .with_from_row("pid", "pid")
                            .with_from_row("startId", "startId")
                            .with_send_keys(["os"])
                            .with_confirm(
                                UiConfirmSpec::new(
                                    t.confirm_kill_title(),
                                    t.confirm_kill_message_data_loss(),
                                )
                                .confirm_label(t.confirm_kill_label())
                                .destructive(true),
                            ),
                    )
                    .icon("delete")
                    .destructive(true),
                ])
                .empty_text(t.no_matching_processes())
                .empty_icon("memory")
                .build(),
        ],
    );

    let detail_sheet = UiSheetSpec::new(
        "{{selTitle}}",
        UiNode::column(
            10.0,
            vec![
                UiNode::text_bound("selDetail")
                    .style("body")
                    .monospace(true)
                    .build(),
                UiNode::section_header(c.command()),
                UiNode::text_bound("selCommand")
                    .style("caption")
                    .monospace(true)
                    .build(),
                UiNode::button("copy_cmd_btn", t.copy_command())
                    .icon("copy")
                    .action(UiActionSpec::copy("{{selCommand}}"))
                    .build(),
                UiNode::row(
                    8.0,
                    vec![
                        UiNode::button("sig_term_btn", t.btn_stop_term())
                            .icon("stop")
                            .destructive(true)
                            .action(
                                UiActionSpec::remote("signal")
                                    .with_arg("sig", "term")
                                    .with_arg("fromSheet", true)
                                    .with_send_keys(["os", "selPid", "selStartId"])
                                    .with_confirm(
                                        UiConfirmSpec::new(
                                            t.confirm_stop_title(),
                                            t.confirm_stop_message(),
                                        )
                                        .confirm_label(c.stop())
                                        .destructive(true),
                                    ),
                            )
                            .build(),
                        UiNode::button("sig_kill_btn", t.btn_kill_kill())
                            .icon("delete")
                            .destructive(true)
                            .action(
                                UiActionSpec::remote("signal")
                                    .with_arg("sig", "kill")
                                    .with_arg("fromSheet", true)
                                    .with_send_keys(["os", "selPid", "selStartId"])
                                    .with_confirm(
                                        UiConfirmSpec::new(
                                            t.confirm_kill_title(),
                                            t.confirm_kill_message(),
                                        )
                                        .confirm_label(t.confirm_kill_label())
                                        .destructive(true),
                                    ),
                            )
                            .build(),
                    ],
                ),
                UiNode::row(
                    8.0,
                    vec![
                        UiNode::button("sig_hup_btn", t.btn_reload_hup())
                            .icon("refresh")
                            .action(
                                UiActionSpec::remote("signal")
                                    .with_arg("sig", "hup")
                                    .with_arg("fromSheet", true)
                                    .with_send_keys(["os", "selPid", "selStartId"]),
                            )
                            .build(),
                        UiNode::button("sig_stop_btn", t.btn_pause())
                            .icon("pause")
                            .action(
                                UiActionSpec::remote("signal")
                                    .with_arg("sig", "stop")
                                    .with_arg("fromSheet", true)
                                    .with_send_keys(["os", "selPid", "selStartId"]),
                            )
                            .build(),
                        UiNode::button("sig_cont_btn", t.btn_resume())
                            .icon("play_arrow")
                            .action(
                                UiActionSpec::remote("signal")
                                    .with_arg("sig", "cont")
                                    .with_arg("fromSheet", true)
                                    .with_send_keys(["os", "selPid", "selStartId"]),
                            )
                            .build(),
                    ],
                ),
            ],
        ),
    );

    UiSpec::new(root)
        .state("os", json!("Linux"))
        .state("query", json!(""))
        .state("kindFilter", json!("user"))
        .state("sortField", json!("cpu"))
        .state("sortDesc", json!(true))
        .state("totalCountText", json!("0"))
        .state("runningDeltaText", json!(""))
        .state("loadText", json!("—"))
        .state("loadDeltaText", json!(""))
        .state("topCpuText", json!("—"))
        .state("topCpuName", json!(""))
        .state("procs", json!([]))
        .state("selPid", json!(0))
        .state("selStartId", json!(""))
        .state("selTitle", json!(""))
        .state("selCommand", json!(""))
        .state("selDetail", json!(""))
        .derived(
            UiDerived::new("filteredProcs", "procs")
                .op(
                    UiDerivedOp::filter_eq("filterBucket")
                        .with_value_key("kindFilter")
                        .with_ignore_values(["all"]),
                )
                .op(UiDerivedOp::search(
                    "query",
                    ["title", "command", "user", "pidText"],
                ))
                .op(
                    UiDerivedOp::sort()
                        .with_field_key("sortField")
                        .with_desc_key("sortDesc")
                        .with_numeric(true),
                ),
        )
        .derived(UiDerived::new("filteredCount", "filteredProcs").op(UiDerivedOp::count()))
        .sheet("proc_detail", detail_sheet)
        .header_action(UiHeaderAction::new(
            "refresh",
            c.refresh(),
            "refresh",
            UiActionSpec::remote("load"),
        ))
        .init_action("load")
        .refresh_action("load")
        .poll(5_000, "load")
}

fn proc_row(p: &Proc, lang: Lang) -> Value {
    let title = format!("{} ({})", p.name, p.pid);
    let cpu_badge = p
        .cpu
        .map(|c| format!("{c:.1}% CPU"))
        .unwrap_or_default();
    let mem_tag = match (p.mem, p.rss_kb) {
        (Some(m), Some(rss)) => format!("{m:.1}% · {}", format_kib(rss)),
        (Some(m), None) => format!("{m:.1}% MEM"),
        (None, Some(rss)) => format_kib(rss),
        (None, None) => String::new(),
    };
    let mut meta_parts = Vec::new();
    if let Some(u) = &p.user {
        meta_parts.push(u.clone());
    }
    if let Some(rs) = p.read_speed.filter(|v| *v >= 1024.0) {
        meta_parts.push(format!("R {}/s", format_bytes(rs as u64)));
    }
    if let Some(ws) = p.write_speed.filter(|v| *v >= 1024.0) {
        meta_parts.push(format!("W {}/s", format_bytes(ws as u64)));
    }

    let filter_bucket = if p.is_kernel_thread {
        "kernel"
    } else {
        "user"
    };

    let t = L10n(lang);
    let c = t.common();
    let mut detail = vec![
        format!("PID: {}  PPID: {}", p.pid, p.ppid.map(|v| v.to_string()).unwrap_or_else(|| "-".into())),
        format!("{}: {}", c.user(), p.user.as_deref().unwrap_or("-")),
        format!("{}: {}", c.state(), stat_description_localized(p.stat.as_deref(), lang)),
        format!(
            "CPU: {}  MEM: {}",
            p.cpu.map(|v| format!("{v:.1}%")).unwrap_or_else(|| "-".into()),
            p.mem.map(|v| format!("{v:.1}%")).unwrap_or_else(|| "-".into())
        ),
        format!(
            "RSS: {}  VSZ: {}",
            p.rss_kb.map(format_kib).unwrap_or_else(|| "-".into()),
            p.vsz_kb.map(format_kib).unwrap_or_else(|| "-".into())
        ),
    ];
    if let Some(threads) = p.threads {
        detail.push(format!(
            "{}: {threads}  Nice: {}",
            t.detail_threads(),
            p.nice.map(|v| v.to_string()).unwrap_or_else(|| "-".into())
        ));
    }
    if let Some(e) = &p.elapsed {
        detail.push(format!(
            "{}: {e}  {}: {}",
            t.detail_elapsed(),
            t.detail_cpu_time(),
            p.time.as_deref().unwrap_or("-")
        ));
    }
    if let Some(tty) = &p.tty {
        detail.push(format!("TTY: {tty}"));
    }
    if p.read_bytes.is_some() || p.write_bytes.is_some() {
        detail.push(format!(
            "{}: R {} / W {}",
            t.detail_disk_io(),
            p.read_bytes.map(|b| format_bytes(b.max(0) as u64)).unwrap_or_else(|| "-".into()),
            p.write_bytes.map(|b| format_bytes(b.max(0) as u64)).unwrap_or_else(|| "-".into())
        ));
    }
    let cmd = truncate_str(&p.command, MAX_CMD_BYTES);

    json!({
        "key": format!("{}-{}", p.pid, p.start_id.as_deref().unwrap_or("")),
        "pid": p.pid,
        "pidText": p.pid.to_string(),
        "startId": p.start_id.clone().unwrap_or_default(),
        "title": title,
        "name": p.name,
        "user": p.user.clone().unwrap_or_default(),
        "command": cmd,
        "cpu": p.cpu.unwrap_or(-1.0),
        "mem": p.mem.unwrap_or(-1.0),
        "rss": p.rss_kb.unwrap_or(-1),
        "readSpeed": p.read_speed.unwrap_or(-1.0),
        "writeSpeed": p.write_speed.unwrap_or(-1.0),
        "cpuBadge": cpu_badge,
        "memTag": mem_tag,
        "meta": meta_parts.join(" · "),
        "filterBucket": filter_bucket,
        "detail": detail.join("\n"),
    })
}

/// The rows of `table`, in its order, as many as a refresh carries. Kernel
/// threads are left out first: idle they tie with an idle service, and a machine
/// with many cores has more of them than fit.
fn shown_rows(table: &ProcessTable, lang: Lang) -> Vec<Value> {
    let (priority, idle_kernel): (Vec<_>, Vec<_>) = table
        .procs
        .iter()
        .enumerate()
        .partition(|(_, p)| !p.is_kernel_thread || p.cpu.unwrap_or(0.0) > 0.0);
    let mut bytes = 0;
    let mut rows: Vec<(usize, Value)> = priority
        .into_iter()
        .chain(idle_kernel)
        .take(MAX_ITEMS_IN_UI)
        .map(|(at, p)| (at, proc_row(p, lang)))
        .take_while(|(_, row)| {
            bytes += row.to_string().len();
            bytes <= MAX_ROWS_BYTES
        })
        .collect();
    rows.sort_by_key(|(at, _)| *at);
    rows.into_iter().map(|(_, row)| row).collect()
}

pub fn build_table_patch(table: &ProcessTable, lang: Lang) -> UiActionResult {
    let running = table
        .procs
        .iter()
        .filter(|p| p.stat.as_deref().is_some_and(|s| s.starts_with('R')))
        .count();
    let kernel = table.procs.iter().filter(|p| p.is_kernel_thread).count();
    let (load_text, load_delta) = match &table.load {
        Some(l) => (format!("{:.2}", l.one), format!("{:.2} · {:.2}", l.five, l.fifteen)),
        None => ("—".into(), String::new()),
    };
    let (top_cpu, top_name) = match table.procs.first() {
        Some(p) => (
            p.cpu.map(|c| format!("{c:.1}%")).unwrap_or_else(|| "—".into()),
            p.name.clone(),
        ),
        None => ("—".into(), String::new()),
    };

    let rows = shown_rows(table, lang);
    let left_out = table.procs.len() - rows.len();

    let t = L10n(lang);
    let mut running_delta = t.running_kernel_summary(running, kernel);
    if left_out > 0 {
        running_delta.push_str(" · ");
        running_delta.push_str(&t.not_listed_count(left_out));
    }

    patch_from(json!({
        "os": table.os,
        "totalCountText": table.procs.len().to_string(),
        "runningDeltaText": running_delta,
        "loadText": load_text,
        "loadDeltaText": load_delta,
        "topCpuText": top_cpu,
        "topCpuName": top_name,
        "procs": rows,
    }))
}

/// Parses Linux `/proc/loadavg` (`1m 5m 15m running/total last_pid`) into
/// `(load_1m, running_tasks, total_tasks)`.
pub fn parse_proc_loadavg(raw: &str) -> Option<(f64, u64, u64)> {
    let mut parts = raw.split_whitespace();
    let load1: f64 = parts.next()?.parse().ok()?;
    if !load1.is_finite() {
        return None;
    }
    let _load5 = parts.next()?;
    let _load15 = parts.next()?;
    let tasks = parts.next()?;
    let (running, total) = tasks.split_once('/')?;
    let running: u64 = running.parse().ok()?;
    let total: u64 = total.parse().ok()?;
    Some((load1, running, total))
}

#[cfg(target_arch = "wasm32")]
mod wasm_entry {
    use super::*;

    wit_bindgen::generate!({
        world: "serverbox:process/process@0.1.0",
        path: ["../../crates/sbm_app_runtime/wit", "wit"],
        generate_all,
    });

    use exports::serverbox::process::api;
    use exports::sbm::app::{probes, ui};
    use sbm::app::{host, metrics, root, shell, types::{Error, Os}};

    sbm_plugin_sdk::define_store!(mod kv, super::sbm::app::store, super::sbm::app::types::Error);

    struct ProcessPlugin;

    const KV_PREV_IO: &str = "prev_io";

    fn is_monitor_sudo_error(err: &Error) -> bool {
        matches!(err, Error::PermissionDenied(m) if sbm_plugin_sdk::is_monitor_sudo_denied(m))
    }

    fn probe_live() -> Result<ProcessTable, Error> {
        let prev = match kv::get_json::<model::IoSnapshot>(KV_PREV_IO) {
            Ok(v) => v,
            Err(err) => {
                host::log(host::Level::Warn, &format!("failed to load prev_io snapshot: {err:?}"));
                None
            }
        };
        let out = shell::exec(model::PROBE_SCRIPT, None)?;
        let stdout = String::from_utf8_lossy(&out.stdout);
        let table = model::parse_probe(&stdout, prev.as_ref());
        let next_io = model::build_io_snapshot(&table);
        if let Err(err) = kv::set_json(KV_PREV_IO, &next_io) {
            host::log(host::Level::Warn, &format!("failed to persist prev_io snapshot: {err:?}"));
        }
        Ok(table)
    }

    fn str_field<'a>(payload: &'a Value, key: &str) -> &'a str {
        payload.get(key).and_then(Value::as_str).unwrap_or("")
    }

    fn i64_field(payload: &Value, key: &str) -> i64 {
        payload
            .get(key)
            .and_then(|v| v.as_i64().or_else(|| v.as_str().and_then(|s| s.parse().ok())))
            .unwrap_or(0)
    }

    fn bool_field(payload: &Value, key: &str) -> bool {
        payload.get(key).and_then(Value::as_bool).unwrap_or(false)
    }

    impl api::Guest for ProcessPlugin {
        fn list_processes(sort: Option<String>, ascending: Option<bool>) -> Result<String, Error> {
            let mut table = probe_live()?;
            if let Some(s) = sort.as_deref() {
                let asc = ascending.unwrap_or(false);
                table.procs.sort_by(|a, b| {
                    let ord = match s {
                        "mem" => a.mem.unwrap_or(-1.0).total_cmp(&b.mem.unwrap_or(-1.0)),
                        "rss" => a.rss_kb.unwrap_or(-1).cmp(&b.rss_kb.unwrap_or(-1)),
                        "pid" => a.pid.cmp(&b.pid),
                        "name" => a.command.to_lowercase().cmp(&b.command.to_lowercase()),
                        _ => a.cpu.unwrap_or(-1.0).total_cmp(&b.cpu.unwrap_or(-1.0)),
                    };
                    if asc { ord } else { ord.reverse() }
                });
            }
            serde_json::to_string(&table).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    impl ui::Guest for ProcessPlugin {
        fn spec() -> Result<String, Error> {
            build_spec(Lang::from_tag(&sbm::app::host::locale()))
                .to_json()
                .map_err(|e| Error::Internal(e.to_string()))
        }

        fn action(action_id: String, payload_json: String) -> Result<String, Error> {
            let lang = Lang::from_tag(&host::locale());
            let t = L10n(lang);
            let payload: Value =
                serde_json::from_str(&payload_json).unwrap_or(Value::Object(Default::default()));
            let result = match action_id.as_str() {
                "load" => {
                    let table = probe_live()?;
                    build_table_patch(&table, lang)
                }
                "signal" => {
                    let os = str_field(&payload, "os");
                    let pid = {
                        let p = i64_field(&payload, "pid");
                        if p > 0 { p } else { i64_field(&payload, "selPid") }
                    };
                    let start_id = {
                        let s = str_field(&payload, "startId");
                        if !s.is_empty() { s } else { str_field(&payload, "selStartId") }
                    };
                    let Some(sig) = model::ProcSignal::parse(str_field(&payload, "sig")) else {
                        return UiActionResult::new()
                            .toast(UiTone::Danger, t.toast_unknown_signal())
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    };
                    let from_sheet = bool_field(&payload, "fromSheet");
                    let Some(cmd) = model::signal_command(os, pid, start_id, sig) else {
                        return UiActionResult::new()
                            .toast(UiTone::Warning, t.toast_missing_start_id())
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    };

                    let first_out = shell::exec(&cmd, None)?;
                    let mut outcome =
                        model::parse_kill_outcome(&String::from_utf8_lossy(&first_out.stdout));
                    if outcome == model::KillOutcome::Denied {
                        match root::exec(&cmd) {
                            Ok(root_out) => {
                                outcome = model::parse_kill_outcome(
                                    &String::from_utf8_lossy(&root_out.stdout),
                                );
                            }
                            Err(err) if is_monitor_sudo_error(&err) => return Err(err),
                            Err(_) => {}
                        }
                    }

                    let table = probe_live()?;
                    let mut res = build_table_patch(&table, lang);
                    if from_sheet {
                        res = res.close_sheet();
                    }
                    match outcome {
                        model::KillOutcome::Succeeded => {
                            res.toast(UiTone::Success, t.toast_signal_sent(sig.name(), pid))
                        }
                        model::KillOutcome::TargetChanged => {
                            res.toast(UiTone::Warning, t.toast_target_changed(pid))
                        }
                        model::KillOutcome::Denied => {
                            res.toast(UiTone::Danger, t.toast_signal_denied(pid))
                        }
                        model::KillOutcome::Failed => {
                            res.toast(UiTone::Danger, t.toast_signal_failed(pid))
                        }
                    }
                }
                _ => UiActionResult::new().toast(UiTone::Warning, t.toast_unknown_action(&action_id)),
            };
            result
                .to_json()
                .map_err(|e| Error::Internal(e.to_string()))
        }

        fn card() -> Result<String, Error> {
            let lang = Lang::from_tag(&sbm::app::host::locale());
            let t = L10n(lang);
            let table = probe_live()?;
            let top: Vec<String> = table
                .procs
                .iter()
                .take(3)
                .map(|p| format!("{} ({:.1}%)", p.name, p.cpu.unwrap_or(0.0)))
                .collect();
            let count_badge = match table.procs.len() {
                1 => t.card_one_process().to_string(),
                n => t.card_processes_count(n),
            };
            let node = UiNode::column(
                6.0,
                vec![
                    UiNode::row(
                        8.0,
                        vec![
                            UiNode::badge(count_badge)
                                .icon("memory")
                                .tone(UiTone::Info)
                                .build(),
                            UiNode::text(
                                table
                                    .load
                                    .as_ref()
                                    .map(|l| {
                                        t.card_load(format!(
                                            "{:.2} {:.2} {:.2}",
                                            l.one, l.five, l.fifteen
                                        ))
                                    })
                                    .unwrap_or_default(),
                            )
                            .style("caption")
                            .monospace(true)
                            .build(),
                        ],
                    ),
                    UiNode::text(if !top.is_empty() {
                        t.card_top(top.join(" · "))
                    } else {
                        String::new()
                    })
                    .style("caption")
                    .build(),
                ],
            );
            serde_json::to_string(&node).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    impl probes::Guest for ProcessPlugin {
        fn spec() -> Result<Vec<probes::ProbeDef>, Error> {
            Ok(vec![probes::ProbeDef {
                id: "proc-loadavg".into(),
                os: vec![Os::Linux],
                source: probes::ProbeSource::ReadFiles(vec!["/proc/loadavg".into()]),
                tier: probes::ProbeTier::Fast,
                priority: 200,
                dedup_key: Some("linux:proc-loadavg".into()),
                requires_root: false,
                timeout_ms: 2000,
            }])
        }

        fn parse(results: Vec<probes::ProbeResult>) -> Result<(), Error> {
            let mut samples = Vec::new();
            for item in results {
                if item.probe_id != "proc-loadavg" {
                    continue;
                }
                if let probes::ProbePayload::Files(blobs) = item.payload {
                    for blob in blobs {
                        if blob.path == "/proc/loadavg"
                            && let Some(bytes) = blob.content
                            && let Ok(text) = std::str::from_utf8(&bytes)
                            && let Some((load1, running, total)) = parse_proc_loadavg(text)
                        {
                            samples.push(metrics::MetricSample {
                                key: "plugin.serverbox.process.load_1m".into(),
                                labels: Vec::new(),
                                value: metrics::MetricValue::Gauge(load1),
                                ts_ms: 0,
                                unit: None,
                            });
                            samples.push(metrics::MetricSample {
                                key: "plugin.serverbox.process.tasks_running".into(),
                                labels: Vec::new(),
                                value: metrics::MetricValue::Gauge(running as f64),
                                ts_ms: 0,
                                unit: None,
                            });
                            samples.push(metrics::MetricSample {
                                key: "plugin.serverbox.process.tasks_total".into(),
                                labels: Vec::new(),
                                value: metrics::MetricValue::Gauge(total as f64),
                                ts_ms: 0,
                                unit: None,
                            });
                        }
                    }
                }
            }
            if !samples.is_empty() {
                metrics::publish(&samples)?;
            }
            Ok(())
        }
    }

    export!(ProcessPlugin);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_proc_loadavg_tasks() {
        assert_eq!(
            parse_proc_loadavg("0.42 0.31 0.25 3/412 19821\n"),
            Some((0.42, 3, 412))
        );
        assert_eq!(parse_proc_loadavg("bad"), None);
    }

    /// 2000 idle kernel threads, whose pids are lower than the services'.
    #[test]
    fn services_are_listed_before_kernel_threads() {
        let mut raw = String::from(
            "SrvBoxProc.Os Linux\nSrvBoxProc.Now 100\nPID PPID USER %CPU %MEM VSZ RSS TTY STAT NI NLWP TIME ELAPSED START_ID READ_BYTES WRITE_BYTES COMMAND\n",
        );
        for pid in 3..2003 {
            raw.push_str(&format!("{pid} 2 root 0.0 0.0 0 0 ? S 0 1 0 1 {pid} - - [kworker/{pid}]\n"));
        }
        raw.push_str("9000 1 root 0.0 0.0 1 1 ? S 0 1 0 1 9000 - - /usr/sbin/sshd -D\n");
        raw.push_str("9001 1 root 5.0 0.0 1 1 ? S 0 1 0 1 9001 - - /usr/bin/busy\n");
        let table = model::parse_probe(&raw, None);
        let rows = shown_rows(&table, Lang::En);
        assert_eq!(rows.len(), MAX_ITEMS_IN_UI);
        let pids: Vec<_> = rows.iter().map(|r| r["pid"].as_i64().unwrap()).collect();
        // In the table's order still: by CPU, then by pid.
        assert_eq!((pids[0], pids[1], pids.last()), (9001, 3, Some(&9000)));

        let patch = build_table_patch(&table, Lang::En).patch;
        assert!(patch["runningDeltaText"].as_str().unwrap().ends_with("1002 not listed"));
        assert_eq!(patch["totalCountText"], "2002");
    }

    #[test]
    fn active_kernel_threads_are_kept_when_user_processes_exceed_limit() {
        let mut raw = String::from(
            "SrvBoxProc.Os Linux\nSrvBoxProc.Now 100\nPID PPID USER %CPU %MEM VSZ RSS TTY STAT NI NLWP TIME ELAPSED START_ID READ_BYTES WRITE_BYTES COMMAND\n",
        );
        raw.push_str("12 2 root 42.5 0.0 0 0 ? R 0 1 0 1 12 - - [kswapd0]\n");
        for pid in 100..(100 + MAX_ITEMS_IN_UI + 50) {
            raw.push_str(&format!("{pid} 1 root 0.0 0.0 1 1 ? S 0 1 0 1 {pid} - - /usr/bin/worker\n"));
        }
        let table = model::parse_probe(&raw, None);
        let rows = shown_rows(&table, Lang::En);
        assert_eq!(rows.len(), MAX_ITEMS_IN_UI);
        assert_eq!(rows[0]["pid"].as_i64(), Some(12));
    }

    #[test]
    fn long_commands_do_not_make_a_refresh_too_long() {
        let mut raw = String::from("PID PPID %CPU COMMAND\n");
        for pid in 1..1500 {
            raw.push_str(&format!("{pid} 1 0.0 /bin/x {}\n", "a".repeat(4000)));
        }
        let patch = build_table_patch(&model::parse_probe(&raw, None), Lang::En);
        let bytes = patch.to_json().unwrap().len();
        assert!((MAX_ROWS_BYTES / 2..2 * MAX_ROWS_BYTES).contains(&bytes), "{bytes}");
    }

    #[test]
    fn spec_stays_within_host_limits() {
        let spec = build_spec(Lang::En);
        assert!(spec.initial_state.len() <= 64);
        assert!(spec.derived.len() <= 32);
        assert!(spec.sheets.len() <= 16);
        let json = spec.to_json().expect("serialize");
        let rt: UiSpec = serde_json::from_str(&json).expect("deserialize");
        assert_eq!(rt, spec);
        assert!(build_spec(Lang::Zh).to_json().unwrap().contains("进程"));
        assert!(build_spec(Lang::ZhTw).to_json().unwrap().contains("處理程序"));
        assert!(build_spec(Lang::De).to_json().unwrap().contains("Prozesse"));
        assert!(build_spec(Lang::Ja).to_json().unwrap().contains("プロセス"));
        assert_eq!(stat_description_localized(Some("S"), Lang::De), "S (Schlafend)");
        assert_eq!(stat_description_localized(Some("R"), Lang::Ja), "R (実行中)");
    }
}
