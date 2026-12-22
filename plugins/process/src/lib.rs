//! Standalone `serverbox.process` plugin for ServerBox App & Monitor.
//!
//! Zero host crate dependencies (`sbm_parser` is NOT imported) and zero `regex`
//! dependency: Linux (procps/BusyBox) and macOS/BSD process probing, I/O rate
//! diffing via `sbm:app/store`, PID-reuse-safe signaling (`pidfd_send_signal` +
//! POSIX fallback), and reactive UI live entirely inside this `wasm32-wasip2`
//! plugin.

pub mod model;

use model::{Proc, ProcessTable, format_bytes, format_kib, stat_description_localized};
#[cfg(target_arch = "wasm32")]
use sbm_plugin_sdk::UiTone;
use sbm_plugin_sdk::{
    UiActionResult, UiActionSpec, UiConfirmSpec, UiDerived, UiDerivedOp, UiHeaderAction,
    UiItemMenuAction, UiNode, UiOption, UiSheetSpec, UiSortOption, UiSpec,
    i18n::{Lang, pick_zh_tw},
};
use serde_json::{Value, json};

const MAX_ITEMS_IN_UI: usize = 500;
const MAX_CMD_BYTES: usize = 512;

use sbm_plugin_sdk::text::truncate_utf8_ellipsis as truncate_str;

fn patch_from(obj: Value) -> UiActionResult {
    UiActionResult::from_object(obj)
}

pub fn build_spec(lang: Lang) -> UiSpec {
    let root = UiNode::column(
        10.0,
        vec![
            UiNode::grid(
                3,
                8.0,
                vec![
                    UiNode::stat(pick_zh_tw(lang, "Processes", "进程", "處理程序"))
                        .value_key("totalCountText")
                        .delta_key("runningDeltaText")
                        .build(),
                    UiNode::stat(pick_zh_tw(lang, "Load", "负载", "負載"))
                        .value_key("loadText")
                        .delta_key("loadDeltaText")
                        .build(),
                    UiNode::stat(pick_zh_tw(lang, "Top CPU", "最高 CPU", "最高 CPU"))
                        .value_key("topCpuText")
                        .delta_key("topCpuName")
                        .build(),
                ],
            ),
            UiNode::row(
                8.0,
                vec![
                    UiNode::search_bar(
                        "proc_search",
                        "query",
                        pick_zh_tw(
                            lang,
                            "Filter by name, command, user, or PID...",
                            "按名称、命令、用户或 PID 筛选...",
                            "依名稱、命令、使用者或 PID 篩選...",
                        ),
                    ),
                    UiNode::sort(
                        "proc_sort",
                        vec![
                            UiSortOption::desc("cpu", "CPU"),
                            UiSortOption::desc("mem", "MEM"),
                            UiSortOption::desc("rss", "RSS"),
                            UiSortOption::desc(
                                "readSpeed",
                                pick_zh_tw(lang, "Read/s", "读取/秒", "讀取/秒"),
                            ),
                            UiSortOption::desc(
                                "writeSpeed",
                                pick_zh_tw(lang, "Write/s", "写入/秒", "寫入/秒"),
                            ),
                            UiSortOption::asc("pid", "PID"),
                            UiSortOption::asc("user", pick_zh_tw(lang, "User", "用户", "使用者")),
                            UiSortOption::asc("name", pick_zh_tw(lang, "Name", "名称", "名稱")),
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
                    UiOption::new("user", pick_zh_tw(lang, "User", "用户", "使用者")),
                    UiOption::new("all", pick_zh_tw(lang, "All (+kernel)", "全部（含内核）", "全部（含核心）")),
                ],
            )
            .selected(["user"])
            .bind("kindFilter")
            .build(),
            UiNode::section_header_bound(
                pick_zh_tw(lang, "Processes", "进程", "處理程序"),
                "filteredCount",
            ),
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
                        pick_zh_tw(lang, "Inspect", "详情", "詳情"),
                        UiActionSpec::open_sheet("proc_detail")
                            .with_from_row("selPid", "pid")
                            .with_from_row("selStartId", "startId")
                            .with_from_row("selTitle", "title")
                            .with_from_row("selCommand", "command")
                            .with_from_row("selDetail", "detail"),
                    )
                    .icon("visibility"),
                    UiItemMenuAction::new(
                        pick_zh_tw(lang, "Stop (SIGTERM)", "停止 (SIGTERM)", "停止 (SIGTERM)"),
                        UiActionSpec::remote("signal")
                            .with_arg("sig", "term")
                            .with_from_row("pid", "pid")
                            .with_from_row("startId", "startId")
                            .with_send_keys(["os"])
                            .with_confirm(
                                UiConfirmSpec::new(
                                    pick_zh_tw(lang, "Stop process (SIGTERM)?", "停止进程 (SIGTERM)？", "停止處理程序 (SIGTERM)？"),
                                    pick_zh_tw(
                                        lang,
                                        "Sends SIGTERM to request this process to exit cleanly. Elevated privileges may be used if owned by another user.",
                                        "发送 SIGTERM 请求该进程正常退出。若属于其他用户，可能需要提权。",
                                        "發送 SIGTERM 請求此處理程序正常退出。若屬於其他使用者，可能需要提權。",
                                    ),
                                )
                                .confirm_label(pick_zh_tw(lang, "Stop", "停止", "停止"))
                                .destructive(true),
                            ),
                    )
                    .icon("stop")
                    .destructive(true),
                    UiItemMenuAction::new(
                        pick_zh_tw(lang, "Force kill (SIGKILL)", "强制终止 (SIGKILL)", "強制終止 (SIGKILL)"),
                        UiActionSpec::remote("signal")
                            .with_arg("sig", "kill")
                            .with_from_row("pid", "pid")
                            .with_from_row("startId", "startId")
                            .with_send_keys(["os"])
                            .with_confirm(
                                UiConfirmSpec::new(
                                    pick_zh_tw(lang, "Force kill process (SIGKILL)?", "强制终止进程 (SIGKILL)？", "強制終止處理程序 (SIGKILL)？"),
                                    pick_zh_tw(
                                        lang,
                                        "Immediately terminates this process without cleanup. Unsaved data may be lost.",
                                        "立即终止该进程且不执行清理，未保存的数据可能丢失。",
                                        "立即終止此處理程序且不執行清理，未儲存的資料可能遺失。",
                                    ),
                                )
                                .confirm_label(pick_zh_tw(lang, "Force kill", "强制终止", "強制終止"))
                                .destructive(true),
                            ),
                    )
                    .icon("delete")
                    .destructive(true),
                ])
                .empty_text(pick_zh_tw(lang, "No matching processes", "无匹配进程", "無符合的處理程序"))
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
                UiNode::section_header(pick_zh_tw(lang, "Command", "命令", "命令")),
                UiNode::text_bound("selCommand")
                    .style("caption")
                    .monospace(true)
                    .build(),
                UiNode::button(
                    "copy_cmd_btn",
                    pick_zh_tw(lang, "Copy command", "复制命令", "複製命令"),
                )
                .icon("copy")
                .action(UiActionSpec::copy("{{selCommand}}"))
                .build(),
                UiNode::row(
                    8.0,
                    vec![
                        UiNode::button(
                            "sig_term_btn",
                            pick_zh_tw(lang, "Stop (TERM)", "停止 (TERM)", "停止 (TERM)"),
                        )
                        .icon("stop")
                        .destructive(true)
                        .action(
                            UiActionSpec::remote("signal")
                                .with_arg("sig", "term")
                                .with_arg("fromSheet", true)
                                .with_send_keys(["os", "selPid", "selStartId"])
                                .with_confirm(
                                    UiConfirmSpec::new(
                                        pick_zh_tw(lang, "Stop process (SIGTERM)?", "停止进程 (SIGTERM)？", "停止處理程序 (SIGTERM)？"),
                                        pick_zh_tw(
                                            lang,
                                            "Sends SIGTERM to request this process to exit cleanly.",
                                            "发送 SIGTERM 请求该进程正常退出。",
                                            "發送 SIGTERM 請求此處理程序正常退出。",
                                        ),
                                    )
                                    .confirm_label(pick_zh_tw(lang, "Stop", "停止", "停止"))
                                    .destructive(true),
                                ),
                        )
                        .build(),
                        UiNode::button(
                            "sig_kill_btn",
                            pick_zh_tw(lang, "Kill (KILL)", "终止 (KILL)", "終止 (KILL)"),
                        )
                        .icon("delete")
                        .destructive(true)
                        .action(
                            UiActionSpec::remote("signal")
                                .with_arg("sig", "kill")
                                .with_arg("fromSheet", true)
                                .with_send_keys(["os", "selPid", "selStartId"])
                                .with_confirm(
                                    UiConfirmSpec::new(
                                        pick_zh_tw(lang, "Force kill process (SIGKILL)?", "强制终止进程 (SIGKILL)？", "強制終止處理程序 (SIGKILL)？"),
                                        pick_zh_tw(
                                            lang,
                                            "Immediately terminates this process without cleanup.",
                                            "立即终止该进程且不执行清理。",
                                            "立即終止此處理程序且不執行清理。",
                                        ),
                                    )
                                    .confirm_label(pick_zh_tw(lang, "Force kill", "强制终止", "強制終止"))
                                    .destructive(true),
                                ),
                        )
                        .build(),
                    ],
                ),
                UiNode::row(
                    8.0,
                    vec![
                        UiNode::button(
                            "sig_hup_btn",
                            pick_zh_tw(lang, "Reload (HUP)", "重载 (HUP)", "重載 (HUP)"),
                        )
                        .icon("refresh")
                        .action(
                            UiActionSpec::remote("signal")
                                .with_arg("sig", "hup")
                                .with_arg("fromSheet", true)
                                .with_send_keys(["os", "selPid", "selStartId"]),
                        )
                        .build(),
                        UiNode::button(
                            "sig_stop_btn",
                            pick_zh_tw(lang, "Pause", "暂停", "暫停"),
                        )
                        .icon("pause")
                        .action(
                            UiActionSpec::remote("signal")
                                .with_arg("sig", "stop")
                                .with_arg("fromSheet", true)
                                .with_send_keys(["os", "selPid", "selStartId"]),
                        )
                        .build(),
                        UiNode::button(
                            "sig_cont_btn",
                            pick_zh_tw(lang, "Resume", "恢复", "恢復"),
                        )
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
            pick_zh_tw(lang, "Refresh", "刷新", "重新整理"),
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

    let mut detail = vec![
        format!("PID: {}  PPID: {}", p.pid, p.ppid.map(|v| v.to_string()).unwrap_or_else(|| "-".into())),
        format!("{}: {}", pick_zh_tw(lang, "User", "用户", "使用者"), p.user.as_deref().unwrap_or("-")),
        format!("{}: {}", pick_zh_tw(lang, "State", "状态", "狀態"), stat_description_localized(p.stat.as_deref(), lang)),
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
    if let Some(t) = p.threads {
        detail.push(format!(
            "{}: {t}  Nice: {}",
            pick_zh_tw(lang, "Threads", "线程", "執行緒"),
            p.nice.map(|v| v.to_string()).unwrap_or_else(|| "-".into())
        ));
    }
    if let Some(e) = &p.elapsed {
        detail.push(format!(
            "{}: {e}  {}: {}",
            pick_zh_tw(lang, "Elapsed", "已运行", "已執行"),
            pick_zh_tw(lang, "CPU Time", "CPU 时间", "CPU 時間"),
            p.time.as_deref().unwrap_or("-")
        ));
    }
    if let Some(tty) = &p.tty {
        detail.push(format!("TTY: {tty}"));
    }
    if p.read_bytes.is_some() || p.write_bytes.is_some() {
        detail.push(format!(
            "{}: R {} / W {}",
            pick_zh_tw(lang, "Disk I/O", "磁盘 I/O", "磁碟 I/O"),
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

    let rows: Vec<Value> = table
        .procs
        .iter()
        .take(MAX_ITEMS_IN_UI)
        .map(|p| proc_row(p, lang))
        .collect();

    let running_delta = match lang {
        Lang::Zh => format!("{running} 运行中 · {kernel} 内核"),
        Lang::ZhTw => format!("{running} 執行中 · {kernel} 核心"),
        _ => format!("{running} running · {kernel} kernel"),
    };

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
                            .toast(
                                UiTone::Danger,
                                pick_zh_tw(lang, "Unknown signal", "未知信号", "未知訊號"),
                            )
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    };
                    let from_sheet = bool_field(&payload, "fromSheet");
                    let Some(cmd) = model::signal_command(os, pid, start_id, sig) else {
                        return UiActionResult::new()
                            .toast(
                                UiTone::Warning,
                                pick_zh_tw(
                                    lang,
                                    "Cannot safely signal process without start_id",
                                    "缺少有效的 start_id，无法安全发送信号",
                                    "缺少有效的 start_id，無法安全發送訊號",
                                ),
                            )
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
                        model::KillOutcome::Succeeded => res.toast(
                            UiTone::Success,
                            match lang {
                                Lang::Zh => format!("已向 PID {pid} 发送 SIG{}", sig.name()),
                                Lang::ZhTw => format!("已向 PID {pid} 發送 SIG{}", sig.name()),
                                _ => format!("Sent SIG{} to PID {pid}", sig.name()),
                            },
                        ),
                        model::KillOutcome::TargetChanged => res.toast(
                            UiTone::Warning,
                            match lang {
                                Lang::Zh => format!("PID {pid} 已退出或变更，列表已刷新"),
                                Lang::ZhTw => format!("PID {pid} 已退出或變更，清單已重新整理"),
                                _ => format!("PID {pid} exited or changed before signal; list refreshed"),
                            },
                        ),
                        model::KillOutcome::Denied => res.toast(
                            UiTone::Danger,
                            match lang {
                                Lang::Zh => format!("无权向 PID {pid} 发送信号"),
                                Lang::ZhTw => format!("無權向 PID {pid} 發送訊號"),
                                _ => format!("Permission denied signaling PID {pid}"),
                            },
                        ),
                        model::KillOutcome::Failed => res.toast(
                            UiTone::Danger,
                            match lang {
                                Lang::Zh => format!("向 PID {pid} 发送信号失败"),
                                Lang::ZhTw => format!("向 PID {pid} 發送訊號失敗"),
                                _ => format!("Failed to signal PID {pid}"),
                            },
                        ),
                    }
                }
                _ => UiActionResult::new().toast(
                    UiTone::Warning,
                    match lang {
                        Lang::Zh => format!("未知操作: {action_id}"),
                        Lang::ZhTw => format!("未知操作: {action_id}"),
                        _ => format!("Unknown action: {action_id}"),
                    },
                ),
            };
            result
                .to_json()
                .map_err(|e| Error::Internal(e.to_string()))
        }

        fn card() -> Result<String, Error> {
            let lang = Lang::from_tag(&sbm::app::host::locale());
            let table = probe_live()?;
            let top: Vec<String> = table
                .procs
                .iter()
                .take(3)
                .map(|p| format!("{} ({:.1}%)", p.name, p.cpu.unwrap_or(0.0)))
                .collect();
            let node = UiNode::column(
                6.0,
                vec![
                    UiNode::row(
                        8.0,
                        vec![
                            UiNode::badge(match lang {
                                Lang::Zh => format!("{} 个进程", table.procs.len()),
                                Lang::ZhTw => format!("{} 個處理程序", table.procs.len()),
                                _ => format!("{} processes", table.procs.len()),
                            })
                            .icon("memory")
                            .tone(UiTone::Info)
                            .build(),
                            UiNode::text(
                                table
                                    .load
                                    .as_ref()
                                    .map(|l| match lang {
                                        Lang::Zh => format!("负载 {:.2} {:.2} {:.2}", l.one, l.five, l.fifteen),
                                        Lang::ZhTw => format!("負載 {:.2} {:.2} {:.2}", l.one, l.five, l.fifteen),
                                        _ => format!("load {:.2} {:.2} {:.2}", l.one, l.five, l.fifteen),
                                    })
                                    .unwrap_or_default(),
                            )
                            .style("caption")
                            .monospace(true)
                            .build(),
                        ],
                    ),
                    UiNode::text(if !top.is_empty() {
                        match lang {
                            Lang::Zh => format!("占用最高: {}", top.join(" · ")),
                            Lang::ZhTw => format!("佔用最高: {}", top.join(" · ")),
                            _ => format!("Top: {}", top.join(" · ")),
                        }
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
    }
}
