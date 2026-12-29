//! Standalone `serverbox.benchmark` plugin for ServerBox App & Monitor.
//!
//! Zero host crate dependencies (`sbm_parser` is NOT imported) and zero `regex`
//! dependency: vendored YABS script decoding, detached `setsid` execution,
//! PID-start-time identity polling, KV-persisted run history, Markdown/JSON
//! export, and side-by-side comparison live inside this `wasm32-wasip2` plugin.

mod l10n {
    sbm_plugin_sdk::define_l10n!("l10n.toml");
}
pub mod model;

use l10n::L10n;
use model::{
    BenchOptions, BenchPollState, BenchRunRecord, LOG_TAIL_BYTES, MAX_LOG_LINES_UI, UPSTREAM_URL,
    UPSTREAM_VERSION, format_decimal_bytes, format_delta, last_lines_capped,
};
#[cfg(target_arch = "wasm32")]
use model::{GeekbenchVersion, estimate, format_bytes};
use sbm_plugin_sdk::{
    UiActionResult, UiActionSpec, UiConfirmSpec, UiDerived, UiDerivedOp, UiFabSpec,
    UiHeaderAction, UiItemMenuAction, UiNode, UiOption, UiSheetSpec, UiSpec, UiTone, i18n::Lang,
};
use serde_json::{Value, json};

#[cfg(target_arch = "wasm32")]
const KV_RUNS: &str = "runs_v1";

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
                    UiNode::stat(c.status())
                        .value_key("statusText")
                        .delta_key("statusSubText")
                        .build(),
                    UiNode::stat(t.stat_runs())
                        .value_key("runsCountText")
                        .delta_key("completedDeltaText")
                        .build(),
                    UiNode::stat(t.stat_latest())
                        .value_key("latestMetricText")
                        .delta_key("latestSubText")
                        .build(),
                ],
            ),
            UiNode::cond("isRunning")
                .truthy(true)
                .then(vec![
                    UiNode::card_builder(vec![
                        UiNode::kv_bound(t.kv_run_id(), "activeRunId", true),
                        UiNode::kv_bound(t.kv_options(), "activeOptionsText", false),
                        UiNode::kv_bound(t.kv_processes(), "activeProcessesText", true),
                        UiNode::log_view_bound("activeLogLines"),
                        UiNode::row(
                            8.0,
                            vec![
                                UiNode::button("poll_now_btn", t.btn_poll_now())
                                    .icon("refresh")
                                    .disabled_key("busy")
                                    .action(UiActionSpec::remote("poll"))
                                    .build(),
                                UiNode::button("cancel_run_btn", t.stop_benchmark())
                                    .icon("stop")
                                    .destructive(true)
                                    .disabled_key("busy")
                                    .action(
                                        UiActionSpec::remote("cancel").with_confirm(
                                            UiConfirmSpec::new(
                                                t.stop_benchmark(),
                                                t.confirm_stop_message(),
                                            )
                                            .confirm_label(c.stop())
                                            .destructive(true),
                                        ),
                                    )
                                    .build(),
                            ],
                        ),
                    ])
                    .title(t.active_benchmark_title())
                    .subtitle(t.active_benchmark_subtitle())
                    .build(),
                ])
                .build(),
            UiNode::search_bar("bench_search", "query", t.filter_placeholder()),
            UiNode::chip_group(
                "bench_filter",
                vec![
                    UiOption::new("all", c.all()),
                    UiOption::new("completed", t.status_completed()),
                    UiOption::new("failed", c.failed()),
                    UiOption::new("cancelled", t.status_cancelled()),
                ],
            )
            .selected(["all"])
            .bind("statusFilter")
            .build(),
            UiNode::section_header_bound(t.history(), "filteredCount"),
            UiNode::item_list("bench_runs_list", "filteredRuns", "id", "title")
                .subtitle_field("subtitle")
                .badge_field("badge")
                .tag_field("trailing")
                .meta_field("meta")
                .row_action(UiActionSpec::remote("open_detail").with_from_row("id", "id"))
                .menu_actions(vec![
                    UiItemMenuAction::new(
                        c.details(),
                        UiActionSpec::remote("open_detail").with_from_row("id", "id"),
                    )
                    .icon("info"),
                    UiItemMenuAction::new(
                        t.copy_markdown(),
                        UiActionSpec::remote("copy_markdown").with_from_row("id", "id"),
                    )
                    .icon("copy"),
                    UiItemMenuAction::new(
                        c.delete(),
                        UiActionSpec::remote("delete_run")
                            .with_from_row("id", "id")
                            .with_confirm(
                                UiConfirmSpec::new(
                                    t.confirm_delete_title(),
                                    t.confirm_delete_message(),
                                )
                                .confirm_label(c.delete())
                                .destructive(true),
                            ),
                    )
                    .icon("delete")
                    .destructive(true),
                ])
                .empty_text(t.empty_runs())
                .empty_icon("speed")
                .build(),
        ],
    );

    let start_sheet = UiSheetSpec::new(
        t.start_sheet_title(),
        UiNode::column(
            10.0,
            vec![
                UiNode::switch("opt_disk", t.opt_disk_label())
                    .subtitle(t.opt_disk_subtitle())
                    .value(true)
                    .bind("optDisk")
                    .build(),
                UiNode::switch("opt_network", t.opt_network_label())
                    .subtitle(t.opt_network_subtitle())
                    .value(true)
                    .bind("optNetwork")
                    .build(),
                UiNode::switch("opt_reduced", t.opt_reduced_label())
                    .subtitle(t.opt_reduced_subtitle())
                    .value(true)
                    .bind("optReducedNetwork")
                    .build(),
                UiNode::switch("opt_cpu", "CPU Geekbench")
                    .subtitle(t.opt_cpu_subtitle())
                    .bind("optCpu")
                    .build(),
                UiNode::select(
                    "opt_gb_ver",
                    vec![
                        UiOption::new("v6", "Geekbench 6"),
                        UiOption::new("v5", "Geekbench 5"),
                        UiOption::new("v4", "Geekbench 4"),
                        UiOption::new("v7", "Geekbench 7"),
                    ],
                )
                .label(t.opt_gb_version_label())
                .value("v6")
                .bind("optGbVersion")
                .build(),
                UiNode::switch("opt_ip_info", t.opt_ip_info_label())
                    .subtitle(t.opt_ip_info_subtitle())
                    .bind("optIpInfo")
                    .build(),
                UiNode::switch("opt_precompiled", t.opt_precompiled_label())
                    .subtitle(t.opt_precompiled_subtitle())
                    .bind("optPrecompiled")
                    .build(),
                UiNode::input("opt_work_dir")
                    .label(t.opt_work_dir_label())
                    .placeholder(t.opt_work_dir_placeholder())
                    .bind("optWorkDir")
                    .build(),
                UiNode::text(t.vendored_yabs_note(UPSTREAM_VERSION, UPSTREAM_URL))
                    .style("caption")
                    .tone(UiTone::Neutral)
                    .build(),
            ],
        ),
    )
    .submit(
        t.btn_start_yabs(),
        UiActionSpec::remote("start").with_send_keys([
            "optDisk",
            "optNetwork",
            "optReducedNetwork",
            "optCpu",
            "optGbVersion",
            "optIpInfo",
            "optPrecompiled",
            "optWorkDir",
        ]),
    );

    let detail_sheet = UiSheetSpec::new(
        t.detail_sheet_title(),
        UiNode::column(
            10.0,
            vec![
                UiNode::kv_bound(t.kv_run_id(), "detailId", true),
                UiNode::kv_bound(c.status(), "detailStatus", false),
                UiNode::kv_bound(t.kv_started_at(), "detailStarted", false),
                UiNode::kv_bound(c.system(), "detailSystem", false),
                UiNode::text_bound("detailMarkdown")
                    .style("body")
                    .monospace(true)
                    .build(),
                UiNode::row(
                    8.0,
                    vec![
                        UiNode::button("copy_md_btn", t.copy_markdown())
                            .icon("copy")
                            .action(UiActionSpec::copy("{{detailMarkdown}}"))
                            .build(),
                        UiNode::button("copy_json_btn", t.copy_json())
                            .icon("code")
                            .action(
                                UiActionSpec::remote("copy_detail_json")
                                    .with_send_keys(["detailJson"]),
                            )
                            .build(),
                    ],
                ),
                UiNode::log_view_bound("detailLogLines"),
            ],
        ),
    );

    let compare_sheet = UiSheetSpec::new(
        t.compare_sheet_title(),
        UiNode::column(
            10.0,
            vec![
                UiNode::text_bound("compareMarkdown")
                    .style("body")
                    .monospace(true)
                    .build(),
                UiNode::button("copy_cmp_btn", t.copy_comparison())
                    .icon("copy")
                    .action(UiActionSpec::copy("{{compareMarkdown}}"))
                    .build(),
            ],
        ),
    );

    UiSpec::new(root)
        .state("runs", json!([]))
        .state("query", json!(""))
        .state("statusFilter", json!("all"))
        .state("busy", json!(false))
        .state("isRunning", json!(false))
        .state("statusText", json!(c.idle()))
        .state("statusSubText", json!(format!("YABS {UPSTREAM_VERSION}")))
        .state("runsCountText", json!("0"))
        .state("completedDeltaText", json!(t.completed_count(0)))
        .state("latestMetricText", json!("—"))
        .state("latestSubText", json!(t.no_completed_runs()))
        .state("activeRunId", json!(""))
        .state("activeOptionsText", json!(""))
        .state("activeProcessesText", json!(""))
        .state("activeLogLines", json!([]))
        .state("optDisk", json!(true))
        .state("optNetwork", json!(true))
        .state("optReducedNetwork", json!(true))
        .state("optCpu", json!(false))
        .state("optGbVersion", json!("v6"))
        .state("optIpInfo", json!(false))
        .state("optPrecompiled", json!(false))
        .state("optWorkDir", json!(""))
        .state("detailId", json!(""))
        .state("detailStatus", json!(""))
        .state("detailStarted", json!(""))
        .state("detailSystem", json!(""))
        .state("detailMarkdown", json!(""))
        .state("detailJson", json!(""))
        .state("detailLogLines", json!([]))
        .state("compareMarkdown", json!(t.compare_placeholder()))
        .derived(
            UiDerived::new("filteredRuns", "runs")
                .op(
                    UiDerivedOp::filter_eq("status")
                        .with_value_key("statusFilter")
                        .with_ignore_values(["all"]),
                )
                .op(UiDerivedOp::search(
                    "query",
                    ["title", "subtitle", "badge", "meta", "searchText"],
                )),
        )
        .derived(UiDerived::new("filteredCount", "filteredRuns").op(UiDerivedOp::count()))
        .sheet("start_sheet", start_sheet)
        .sheet("detail_sheet", detail_sheet)
        .sheet("compare_sheet", compare_sheet)
        .header_action(UiHeaderAction::new(
            "compare",
            t.action_compare_latest(),
            "compare",
            UiActionSpec::remote("open_compare"),
        ))
        .header_action(UiHeaderAction::new(
            "refresh",
            c.refresh(),
            "refresh",
            UiActionSpec::remote("load"),
        ))
        .fab(UiFabSpec::new(
            t.fab_new_run(),
            "add",
            UiActionSpec::remote("open_start"),
        ))
        .init_action("load")
        .refresh_action("load")
        .poll(5_000, "poll")
}

fn options_summary(opts: &BenchOptions, lang: Lang) -> String {
    let t = L10n(lang);
    let mut parts = Vec::new();
    if opts.disk {
        parts.push(t.opt_summary_disk().to_string());
    }
    if opts.network {
        parts.push(
            if opts.reduced_network {
                t.opt_summary_net_3()
            } else {
                t.opt_summary_net_7()
            }
            .to_string(),
        );
    }
    if opts.cpu {
        parts.push(format!("GB{}", opts.geekbench_version.digit()));
    }
    if parts.is_empty() {
        t.opt_summary_sysinfo_only().to_string()
    } else {
        parts.join(" · ")
    }
}

fn run_summary_line(run: &BenchRunRecord, lang: Lang) -> String {
    let t = L10n(lang);
    if let Some(p) = run.parsed() {
        let headline = p.headline();
        if headline == "System info collected" {
            return t.system_info_collected().to_string();
        }
        return headline;
    }
    if !run.error.is_empty() {
        return t.run_error_summary(&run.error);
    }
    options_summary(&run.options, lang)
}

fn status_label(status: &str, lang: Lang) -> &str {
    let t = L10n(lang);
    let c = t.common();
    match status {
        "running" => c.running(),
        "completed" => t.status_completed(),
        "failed" => c.failed(),
        "cancelled" => t.status_cancelled(),
        other => other,
    }
}

pub fn run_markdown(run: &BenchRunRecord, lang: Lang) -> String {
    if let Some(p) = run.parsed() {
        return p.to_markdown(&run.started_at);
    }
    let t = L10n(lang);
    let note = if !run.error.is_empty() {
        t.markdown_run_error(&run.error)
    } else {
        t.markdown_no_json().to_string()
    };
    if run.log.trim().is_empty() {
        note
    } else {
        format!("{note}\n\n```\n{}\n```", run.log.trim_end())
    }
}

pub fn build_compare_markdown(a: &BenchRunRecord, b: &BenchRunRecord, lang: Lang) -> String {
    let t = L10n(lang);
    let (Some(pa), Some(pb)) = (a.parsed(), b.parsed()) else {
        return t.compare_missing_results().to_string();
    };
    let mut md = format!("{}\n\n", t.compare_header(&a.started_at, &b.started_at));
    if !pa.fio.is_empty() || !pb.fio.is_empty() {
        md.push_str(t.compare_disk_heading());
        md.push('\n');
        for fa in &pa.fio {
            if let Some(fb) = pb.fio.iter().find(|x| x.bs.eq_ignore_ascii_case(&fa.bs)) {
                let va = fa.total_bytes_per_sec();
                let vb = fb.total_bytes_per_sec();
                let sa = va.map(format_decimal_bytes).unwrap_or_else(|| "—".into());
                let sb = vb.map(format_decimal_bytes).unwrap_or_else(|| "—".into());
                let delta = match (va, vb) {
                    (Some(x), Some(y)) => format_delta(x, y),
                    _ => "—".into(),
                };
                md.push_str(&format!("  {:<4}  {sa} -> {sb} ({delta})\n", fa.bs));
            }
        }
        md.push('\n');
    }
    if let (Some(ga), Some(gb)) = (pa.geekbench.first(), pb.geekbench.first()) {
        md.push_str("CPU (Geekbench)\n");
        if let (Some(sa), Some(sb)) = (ga.single, gb.single) {
            md.push_str(&format!(
                "  {}: {sa} -> {sb} ({})\n",
                t.compare_single(),
                format_delta(sa as f64, sb as f64)
            ));
        }
        if let (Some(ma), Some(mb)) = (ga.multi, gb.multi) {
            md.push_str(&format!(
                "  {}:  {ma} -> {mb} ({})\n",
                t.compare_multi(),
                format_delta(ma as f64, mb as f64)
            ));
        }
    }
    md
}

pub fn build_state_patch(
    runs: &[BenchRunRecord],
    live: Option<&BenchPollState>,
    lang: Lang,
) -> UiActionResult {
    let t = L10n(lang);
    let c = t.common();
    let active = runs.iter().find(|r| r.status == "running");
    let completed: Vec<&BenchRunRecord> = runs.iter().filter(|r| r.status == "completed").collect();

    let (status_text, status_sub) = if let Some(r) = active {
        (c.running().to_string(), options_summary(&r.options, lang))
    } else {
        (c.idle().to_string(), format!("YABS {UPSTREAM_VERSION}"))
    };

    let (latest_metric, latest_sub) = if let Some(r) = completed.first() {
        (run_summary_line(r, lang), r.started_at.clone())
    } else {
        ("—".to_string(), t.no_completed_runs().to_string())
    };

    let items: Vec<Value> = runs
        .iter()
        .map(|r| {
            let parsed = r.parsed();
            let cpu = parsed.as_ref().map(|p| p.cpu_model.as_str()).unwrap_or("");
            let badge = status_label(&r.status, lang);
            let trailing = r
                .exit_code
                .map(|code| t.exit_code_tag(code))
                .unwrap_or_default();
            json!({
                "id": r.id,
                "title": run_summary_line(r, lang),
                "subtitle": format!("{} · {}", r.started_at, options_summary(&r.options, lang)),
                "badge": badge,
                "trailing": trailing,
                "meta": cpu,
                "status": r.status,
                "searchText": format!("{} {} {} {} {} {}", r.id, r.started_at, cpu, r.error, r.status, badge),
            })
        })
        .collect();

    let active_log_lines: Vec<String> = live
        .map(|l| last_lines_capped(&l.log, LOG_TAIL_BYTES, MAX_LOG_LINES_UI))
        .or_else(|| {
            active.map(|r| last_lines_capped(&r.log, LOG_TAIL_BYTES, MAX_LOG_LINES_UI))
        })
        .unwrap_or_default();

    let active_procs = live
        .map(|l| l.processes.lines().collect::<Vec<_>>().join(" | "))
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| t.starting_ellipsis().to_string());

    let completed_delta = t.completed_count(completed.len());

    patch_from(json!({
        "runs": items,
        "isRunning": active.is_some(),
        "statusText": status_text,
        "statusSubText": status_sub,
        "runsCountText": runs.len().to_string(),
        "completedDeltaText": completed_delta,
        "latestMetricText": latest_metric,
        "latestSubText": latest_sub,
        "activeRunId": active.map(|r| r.id.as_str()).unwrap_or(""),
        "activeOptionsText": active.map(|r| options_summary(&r.options, lang)).unwrap_or_default(),
        "activeProcessesText": active_procs,
        "activeLogLines": active_log_lines,
        "busy": false,
    }))
}

#[cfg(target_arch = "wasm32")]
mod wasm {
    use super::*;
    use model::{
        BASH_PRESENT, CANCELLED_EXIT_CODE, LOG_STORE_BYTES, MAX_COPY_BYTES, MAX_KV_BUDGET_BYTES,
        MAX_LOG_LINES_UI, SCRIPT_ASSET_B64, SCRIPT_INSTALLED, SCRIPT_PRESENT, STARTED,
        cancel_script, cap_log, cleanup_script, decode_asset, fit_runs_to_budget, install_script,
        last_lines_capped, launcher, next_run_id, now_iso_script, poll_script, probe_script,
        run_dir, start_script, validate_work_dir_localized,
    };

    wit_bindgen::generate!({
        world: "serverbox:benchmark/benchmark@0.1.0",
        path: ["../../crates/sbm_app_runtime/wit", "wit"],
        generate_all,
    });

    use exports::serverbox::benchmark::api;
    use exports::sbm::app::ui;
    use sbm::app::shell;
    use sbm::app::types::Error;

    sbm_plugin_sdk::define_store!(mod kv, super::sbm::app::store, super::sbm::app::types::Error);

    struct BenchmarkPlugin;

    fn load_runs() -> Vec<BenchRunRecord> {
        kv::get_json::<Vec<BenchRunRecord>>(KV_RUNS)
            .ok()
            .flatten()
            .unwrap_or_default()
    }

    fn save_runs(runs: &mut Vec<BenchRunRecord>) -> Result<(), Error> {
        let encoded = fit_runs_to_budget(runs, MAX_KV_BUDGET_BYTES)
            .map_err(Error::Internal)?;
        kv::set_string(KV_RUNS, &encoded)
    }

    fn now_iso() -> String {
        shell::exec(now_iso_script(), None)
            .ok()
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "unknown".to_string())
    }

    fn exec_stdout(script: &str, stdin: Option<&[u8]>) -> Result<String, Error> {
        let out = shell::exec(script, stdin)?;
        Ok(String::from_utf8_lossy(&out.stdout).into_owned())
    }

    fn sync_active_run(runs: &mut Vec<BenchRunRecord>) -> Option<BenchPollState> {
        let idx = runs.iter().position(|r| r.status == "running")?;
        let dir = runs[idx].run_dir.clone();
        let run_id = runs[idx].id.clone();

        let out = shell::exec(&poll_script(&dir), None).ok()?;
        let stdout = String::from_utf8_lossy(&out.stdout);
        let state = BenchPollState::parse(&stdout);
        if !state.answered {
            return Some(state);
        }

        if !state.log.is_empty() {
            runs[idx].log = cap_log(&state.log, LOG_STORE_BYTES);
        }
        if state.result_json.is_some() {
            runs[idx].result_json = state.result_json.clone();
        }

        let mut terminal = false;
        if state.finished() {
            let code = state.exit_code.unwrap_or(1);
            runs[idx].exit_code = Some(code);
            runs[idx].finished_at = Some(now_iso());
            if code == CANCELLED_EXIT_CODE {
                runs[idx].status = "cancelled".into();
            } else if code == 0 {
                runs[idx].status = "completed".into();
            } else {
                runs[idx].status = "failed".into();
                runs[idx].error = "nonzero_exit".into();
            }
            terminal = true;
        } else if state.died_without_reporting() {
            runs[idx].finished_at = Some(now_iso());
            runs[idx].status = "failed".into();
            runs[idx].error = "no_exit_code".into();
            terminal = true;
        }

        let saved = save_runs(runs).is_ok();
        if terminal
            && saved
            && let Some(clean_cmd) = cleanup_script(&dir, &run_id)
        {
            let _ = shell::exec(&clean_cmd, None);
        }
        Some(state)
    }

    fn bool_field(p: &Value, k: &str, default: bool) -> bool {
        p.get(k).and_then(Value::as_bool).unwrap_or(default)
    }

    fn str_field<'a>(p: &'a Value, k: &str) -> &'a str {
        p.get(k).and_then(Value::as_str).unwrap_or("")
    }

    fn detail_patch(run: &BenchRunRecord, lang: Lang) -> UiActionResult {
        let parsed = run.parsed();
        let system = parsed
            .as_ref()
            .map(|p| {
                let mut parts = Vec::new();
                if !p.distro.is_empty() {
                    parts.push(p.distro.clone());
                }
                if !p.cpu_model.is_empty() {
                    parts.push(p.cpu_model.clone());
                }
                if let Some(ram) = p.ram_bytes {
                    parts.push(format_bytes(ram));
                }
                parts.join(" · ")
            })
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| options_summary(&run.options, lang));

        let md = run_markdown(run, lang);

        let log_lines: Vec<String> =
            last_lines_capped(&run.log, LOG_TAIL_BYTES, MAX_LOG_LINES_UI);

        patch_from(json!({
            "detailId": run.id,
            "detailStatus": status_label(&run.status, lang),
            "detailStarted": run.started_at,
            "detailSystem": system,
            "detailMarkdown": md,
            "detailJson": run.result_json.as_deref().unwrap_or(""),
            "detailLogLines": log_lines,
        }))
        .open_sheet("detail_sheet")
    }

    impl api::Guest for BenchmarkPlugin {
        fn get_state() -> Result<String, Error> {
            let mut runs = load_runs();
            let live = sync_active_run(&mut runs);
            serde_json::to_string(&json!({
                "runs": runs,
                "live": live,
            }))
            .map_err(|e| Error::Internal(e.to_string()))
        }
    }

    impl ui::Guest for BenchmarkPlugin {
        fn spec() -> Result<String, Error> {
            build_spec(Lang::from_tag(&sbm::app::host::locale()))
                .to_json()
                .map_err(|e| Error::Internal(e.to_string()))
        }

        fn action(action_id: String, payload_json: String) -> Result<String, Error> {
            let lang = Lang::from_tag(&sbm::app::host::locale());
            let t = L10n(lang);
            let payload: Value =
                serde_json::from_str(&payload_json).unwrap_or(Value::Object(Default::default()));
            let result = match action_id.as_str() {
                "load" => {
                    let mut runs = load_runs();
                    let live = sync_active_run(&mut runs);
                    build_state_patch(&runs, live.as_ref(), lang)
                }
                "poll" => {
                    let mut runs = load_runs();
                    if runs.iter().any(|r| r.status == "running") {
                        let live = sync_active_run(&mut runs);
                        build_state_patch(&runs, live.as_ref(), lang)
                    } else {
                        UiActionResult::new()
                    }
                }
                "open_start" => {
                    let runs = load_runs();
                    if runs.iter().any(|r| r.status == "running") {
                        UiActionResult::new().toast(UiTone::Warning, t.toast_already_running())
                    } else {
                        UiActionResult::new().open_sheet("start_sheet")
                    }
                }
                "start" => {
                    let mut runs = load_runs();
                    if runs.iter().any(|r| r.status == "running") {
                        return UiActionResult::new()
                            .toast(UiTone::Warning, t.toast_already_running())
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    }
                    let opts = BenchOptions {
                        disk: bool_field(&payload, "optDisk", true),
                        network: bool_field(&payload, "optNetwork", true),
                        reduced_network: bool_field(&payload, "optReducedNetwork", true),
                        cpu: bool_field(&payload, "optCpu", false),
                        geekbench_version: GeekbenchVersion::from_str_lenient(str_field(
                            &payload,
                            "optGbVersion",
                        )),
                        ip_info: bool_field(&payload, "optIpInfo", false),
                        prefer_precompiled_binaries: bool_field(
                            &payload,
                            "optPrecompiled",
                            false,
                        ),
                        work_dir: str_field(&payload, "optWorkDir").trim().to_string(),
                    };
                    if let Err(msg) = validate_work_dir_localized(&opts.work_dir, lang) {
                        return UiActionResult::new()
                            .toast(UiTone::Danger, msg)
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    }

                    let probe = exec_stdout(&probe_script(), None)?;
                    let os_line = probe.lines().next().unwrap_or("").trim();
                    if !os_line.eq_ignore_ascii_case("Linux") {
                        return UiActionResult::new()
                            .toast(UiTone::Danger, t.toast_requires_linux(os_line))
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    }

                    if !probe.lines().any(|l| l.trim() == BASH_PRESENT) {
                        return UiActionResult::new()
                            .toast(UiTone::Danger, t.toast_requires_bash())
                            .open_deps(["bash"])
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    }

                    if !probe.lines().any(|l| l.trim() == SCRIPT_PRESENT) {
                        let decoded = decode_asset(SCRIPT_ASSET_B64).ok_or_else(|| {
                            Error::Internal("Failed to decode bundled YABS script.".into())
                        })?;
                        let inst = exec_stdout(&install_script(), Some(decoded.as_bytes()))?;
                        if !inst.contains(SCRIPT_INSTALLED) {
                            return Err(Error::Internal("Failed to install YABS script.".into()));
                        }
                    }

                    let started_at = now_iso();
                    let run_id = next_run_id(&started_at, &runs);
                    let dir = run_dir(&opts.work_dir);
                    let record = BenchRunRecord {
                        id: run_id.clone(),
                        started_at,
                        finished_at: None,
                        status: "running".into(),
                        options: opts.clone(),
                        run_dir: dir,
                        exit_code: None,
                        error: String::new(),
                        result_json: None,
                        log: String::new(),
                    };
                    // Pre-fit KV budget before spawning the remote process so
                    // we never leave an untracked orphan process if KV fails.
                    let mut next_runs = runs.clone();
                    next_runs.insert(0, record);
                    save_runs(&mut next_runs)?;

                    let launcher_sh = launcher(&opts);
                    let start_out = match exec_stdout(
                        &start_script(&opts, &run_id),
                        Some(launcher_sh.as_bytes()),
                    ) {
                        Ok(out) if out.contains(STARTED) => out,
                        Ok(_) => {
                            let _ = save_runs(&mut runs);
                            return Err(Error::Internal(
                                "Failed to detach YABS benchmark launcher.".into(),
                            ));
                        }
                        Err(e) => {
                            let _ = save_runs(&mut runs);
                            return Err(e);
                        }
                    };
                    let _ = start_out;
                    let est = estimate(&opts);
                    build_state_patch(&next_runs, None, lang)
                        .close_sheet()
                        .toast(UiTone::Success, t.toast_started(est.minutes))
                }
                "cancel" => {
                    let mut runs = load_runs();
                    if let Some(idx) = runs.iter().position(|r| r.status == "running") {
                        let dir = runs[idx].run_dir.clone();
                        let run_id = runs[idx].id.clone();
                        let confirmed = shell::exec(&cancel_script(&dir), None)
                            .ok()
                            .is_some_and(|out| {
                                out.status == 0
                                    && String::from_utf8_lossy(&out.stdout)
                                        .lines()
                                        .any(|l| l.trim() == model::CANCELLED)
                            });
                        if !confirmed {
                            return build_state_patch(&runs, None, lang)
                                .toast(UiTone::Danger, t.toast_stop_unconfirmed())
                                .to_json()
                                .map_err(|e| Error::Internal(e.to_string()));
                        }
                        if let Some(clean_cmd) = cleanup_script(&dir, &run_id) {
                            let _ = shell::exec(&clean_cmd, None);
                        }
                        runs[idx].status = "cancelled".into();
                        runs[idx].exit_code = Some(CANCELLED_EXIT_CODE);
                        runs[idx].finished_at = Some(now_iso());
                        save_runs(&mut runs)?;
                        build_state_patch(&runs, None, lang)
                            .toast(UiTone::Warning, t.toast_stopped())
                    } else {
                        build_state_patch(&runs, None, lang)
                    }
                }
                "open_detail" => {
                    let id = str_field(&payload, "id");
                    let runs = load_runs();
                    let run = runs
                        .iter()
                        .find(|r| r.id == id)
                        .ok_or_else(|| Error::NotFound(format!("Run '{id}' not found")))?;
                    detail_patch(run, lang)
                }
                "copy_markdown" => {
                    let id = str_field(&payload, "id");
                    let runs = load_runs();
                    let run = runs
                        .iter()
                        .find(|r| r.id == id)
                        .ok_or_else(|| Error::NotFound(format!("Run '{id}' not found")))?;
                    let md = cap_log(&run_markdown(run, lang), MAX_COPY_BYTES);
                    UiActionResult::new()
                        .copy(md)
                        .toast(UiTone::Success, t.toast_markdown_copied())
                }
                "copy_detail_json" => {
                    let raw = str_field(&payload, "detailJson");
                    if raw.is_empty() {
                        UiActionResult::new().toast(UiTone::Warning, t.toast_no_json())
                    } else {
                        UiActionResult::new()
                            .copy(cap_log(raw, MAX_COPY_BYTES))
                            .toast(UiTone::Success, t.toast_json_copied())
                    }
                }
                "delete_run" => {
                    let id = str_field(&payload, "id");
                    let mut runs = load_runs();
                    if let Some(pos) = runs.iter().position(|r| r.id == id) {
                        if runs[pos].status == "running" {
                            return Err(Error::FailedPrecondition(t.err_delete_running().into()));
                        }
                        let run = runs.remove(pos);
                        if let Some(clean_cmd) = cleanup_script(&run.run_dir, &run.id) {
                            let _ = shell::exec(&clean_cmd, None);
                        }
                        save_runs(&mut runs)?;
                    }
                    build_state_patch(&runs, None, lang)
                        .toast(UiTone::Success, t.toast_run_deleted())
                }
                "open_compare" => {
                    let runs = load_runs();
                    let completed: Vec<&BenchRunRecord> = runs
                        .iter()
                        .filter(|r| r.status == "completed" && r.result_json.is_some())
                        .collect();
                    if completed.len() < 2 {
                        UiActionResult::new().toast(UiTone::Info, t.toast_compare_need_two())
                    } else {
                        let a = completed[1];
                        let b = completed[0];
                        let md = build_compare_markdown(a, b, lang);
                        patch_from(json!({ "compareMarkdown": md })).open_sheet("compare_sheet")
                    }
                }
                other => return Err(Error::InvalidArgument(format!("unknown action '{other}'"))),
            };

            serde_json::to_string(&result).map_err(|e| Error::Internal(e.to_string()))
        }

        fn card() -> Result<String, Error> {
            let lang = Lang::from_tag(&sbm::app::host::locale());
            let t = L10n(lang);
            let c = t.common();
            let runs = load_runs();
            let active = runs.iter().find(|r| r.status == "running");
            let latest = runs.iter().find(|r| r.status == "completed");
            let (badge, tone, detail) = if let Some(r) = active {
                (
                    c.running().to_string(),
                    UiTone::Warning,
                    t.card_active_detail(options_summary(&r.options, lang)),
                )
            } else if let Some(r) = latest {
                let count_badge = match runs.len() {
                    1 => t.card_one_run().to_string(),
                    n => t.card_runs_count(n),
                };
                (
                    count_badge,
                    UiTone::Success,
                    t.card_latest_detail(run_summary_line(r, lang)),
                )
            } else {
                return serde_json::to_string(&UiNode::hidden())
                    .map_err(|e| Error::Internal(e.to_string()));
            };

            let node = UiNode::column(
                6.0,
                vec![
                    UiNode::row(
                        8.0,
                        vec![
                            UiNode::badge(badge)
                                .icon("speed")
                                .tone(tone)
                                .build(),
                            UiNode::text(format!("YABS {UPSTREAM_VERSION}"))
                                .style("caption")
                                .monospace(true)
                                .build(),
                        ],
                    ),
                    UiNode::text(detail).style("caption").build(),
                ],
            );
            serde_json::to_string(&node).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    export!(BenchmarkPlugin);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn spec_stays_within_host_limits() {
        let spec = build_spec(Lang::En);
        assert!(spec.initial_state.len() <= 64);
        assert!(spec.derived.len() <= 32);
        assert!(spec.sheets.len() <= 16);
        let json = spec.to_json().expect("serialize");
        let rt: UiSpec = serde_json::from_str(&json).expect("deserialize");
        assert_eq!(rt, spec);
        assert!(build_spec(Lang::Zh).to_json().unwrap().contains("历史记录"));
        assert!(build_spec(Lang::ZhTw).to_json().unwrap().contains("歷史紀錄"));
        assert!(build_spec(Lang::De).to_json().unwrap().contains("Verlauf"));
        assert!(build_spec(Lang::Ja).to_json().unwrap().contains("履歴"));
        assert!(model::validate_work_dir_localized("-rf", Lang::Zh).is_err());
        assert!(
            model::validate_work_dir_localized("-rf", Lang::De)
                .unwrap_err()
                .contains("Arbeitsverzeichnisses")
        );
    }
}
