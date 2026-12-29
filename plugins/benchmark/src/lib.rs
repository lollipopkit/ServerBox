//! Standalone `serverbox.benchmark` plugin for ServerBox App & Monitor.
//!
//! Zero host crate dependencies (`sbm_parser` is NOT imported) and zero `regex`
//! dependency: vendored YABS script decoding, detached `setsid` execution,
//! PID-start-time identity polling, KV-persisted run history, Markdown/JSON
//! export, and side-by-side comparison live inside this `wasm32-wasip2` plugin.

pub mod model;

use model::{
    BenchOptions, BenchPollState, BenchRunRecord, LOG_TAIL_BYTES, MAX_LOG_LINES_UI, UPSTREAM_URL,
    UPSTREAM_VERSION, format_decimal_bytes, format_delta, last_lines_capped,
};
#[cfg(target_arch = "wasm32")]
use model::{GeekbenchVersion, estimate, format_bytes};
use sbm_plugin_sdk::{
    UiActionResult, UiActionSpec, UiConfirmSpec, UiDerived, UiDerivedOp, UiFabSpec,
    UiHeaderAction, UiItemMenuAction, UiNode, UiOption, UiSheetSpec, UiSpec, UiTone,
    i18n::{Lang, pick_zh_tw},
};
use serde_json::{Value, json};

#[cfg(target_arch = "wasm32")]
const KV_RUNS: &str = "runs_v1";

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
                    UiNode::stat(pick_zh_tw(lang, "Status", "状态", "狀態"))
                        .value_key("statusText")
                        .delta_key("statusSubText")
                        .build(),
                    UiNode::stat(pick_zh_tw(lang, "Runs", "运行次数", "執行次數"))
                        .value_key("runsCountText")
                        .delta_key("completedDeltaText")
                        .build(),
                    UiNode::stat(pick_zh_tw(lang, "Latest", "最新", "最新"))
                        .value_key("latestMetricText")
                        .delta_key("latestSubText")
                        .build(),
                ],
            ),
            UiNode::cond("isRunning")
                .truthy(true)
                .then(vec![
                    UiNode::card_builder(vec![
                        UiNode::kv_bound(pick_zh_tw(lang, "Run ID", "运行 ID", "執行 ID"), "activeRunId", true),
                        UiNode::kv_bound(pick_zh_tw(lang, "Options", "选项", "選項"), "activeOptionsText", false),
                        UiNode::kv_bound(pick_zh_tw(lang, "Processes", "进程", "處理程序"), "activeProcessesText", true),
                        UiNode::log_view_bound("activeLogLines"),
                        UiNode::row(
                            8.0,
                            vec![
                                UiNode::button(
                                    "poll_now_btn",
                                    pick_zh_tw(lang, "Poll Now", "立即刷新", "立即更新"),
                                )
                                .icon("refresh")
                                .disabled_key("busy")
                                .action(UiActionSpec::remote("poll"))
                                .build(),
                                UiNode::button(
                                    "cancel_run_btn",
                                    pick_zh_tw(lang, "Stop Benchmark", "停止测试", "停止測試"),
                                )
                                .icon("stop")
                                .destructive(true)
                                .disabled_key("busy")
                                .action(
                                    UiActionSpec::remote("cancel").with_confirm(
                                        UiConfirmSpec::new(
                                            pick_zh_tw(lang, "Stop Benchmark", "停止测试", "停止測試"),
                                            pick_zh_tw(
                                                lang,
                                                "Stop the running benchmark and discard incomplete results?",
                                                "停止正在运行的基准测试并丢弃未完成的结果？",
                                                "停止執行中的基準測試並捨棄未完成的結果？",
                                            ),
                                        )
                                        .confirm_label(pick_zh_tw(lang, "Stop", "停止", "停止"))
                                        .destructive(true),
                                    ),
                                )
                                .build(),
                            ],
                        ),
                    ])
                    .title(pick_zh_tw(lang, "Active Benchmark", "正在运行的测试", "執行中的測試"))
                    .subtitle(pick_zh_tw(lang, "Detached YABS run (polling every 5s)", "YABS 后台运行中（每 5 秒轮询）", "YABS 背景執行中（每 5 秒輪詢）"))
                    .build(),
                ])
                .build(),
            UiNode::search_bar(
                "bench_search",
                "query",
                pick_zh_tw(lang, "Filter history by date, status, CPU, or metric...", "按日期、状态、CPU 或指标筛选历史...", "依日期、狀態、CPU 或指標篩選歷史..."),
            ),
            UiNode::chip_group(
                "bench_filter",
                vec![
                    UiOption::new("all", pick_zh_tw(lang, "All", "全部", "全部")),
                    UiOption::new("completed", pick_zh_tw(lang, "Completed", "已完成", "已完成")),
                    UiOption::new("failed", pick_zh_tw(lang, "Failed", "失败", "失敗")),
                    UiOption::new("cancelled", pick_zh_tw(lang, "Cancelled", "已取消", "已取消")),
                ],
            )
            .selected(["all"])
            .bind("statusFilter")
            .build(),
            UiNode::section_header_bound(
                pick_zh_tw(lang, "History", "历史记录", "歷史紀錄"),
                "filteredCount",
            ),
            UiNode::item_list("bench_runs_list", "filteredRuns", "id", "title")
                .subtitle_field("subtitle")
                .badge_field("badge")
                .tag_field("trailing")
                .meta_field("meta")
                .row_action(UiActionSpec::remote("open_detail").with_from_row("id", "id"))
                .menu_actions(vec![
                    UiItemMenuAction::new(
                        pick_zh_tw(lang, "Details", "详情", "詳情"),
                        UiActionSpec::remote("open_detail").with_from_row("id", "id"),
                    )
                    .icon("info"),
                    UiItemMenuAction::new(
                        pick_zh_tw(lang, "Copy Markdown", "复制 Markdown", "複製 Markdown"),
                        UiActionSpec::remote("copy_markdown").with_from_row("id", "id"),
                    )
                    .icon("copy"),
                    UiItemMenuAction::new(
                        pick_zh_tw(lang, "Delete", "删除", "刪除"),
                        UiActionSpec::remote("delete_run")
                            .with_from_row("id", "id")
                            .with_confirm(
                                UiConfirmSpec::new(
                                    pick_zh_tw(lang, "Delete Run", "删除记录", "刪除紀錄"),
                                    pick_zh_tw(lang, "Delete this benchmark run from history?", "从历史记录中删除此次基准测试？", "從歷史紀錄中刪除此基準測試？"),
                                )
                                .confirm_label(pick_zh_tw(lang, "Delete", "删除", "刪除"))
                                .destructive(true),
                            ),
                    )
                    .icon("delete")
                    .destructive(true),
                ])
                .empty_text(pick_zh_tw(
                    lang,
                    "No benchmark runs yet. Tap New Run to start a detached YABS benchmark.",
                    "暂无基准测试记录，点击新建运行开始后台 YABS 测试。",
                    "尚無基準測試紀錄，點選新增執行開始背景 YABS 測試。",
                ))
                .empty_icon("speed")
                .build(),
        ],
    );

    let start_sheet = UiSheetSpec::new(
        pick_zh_tw(lang, "New Benchmark Run", "新建基准测试", "新增基準測試"),
        UiNode::column(
            10.0,
            vec![
                UiNode::switch("opt_disk", pick_zh_tw(lang, "Disk performance (fio)", "磁盘性能 (fio)", "磁碟效能 (fio)"))
                    .subtitle(pick_zh_tw(lang, "4k/64k/512k/1m mixed read/write, requires ~2 GB free", "4k/64k/512k/1m 混合读写，约需 2 GB 可用空间", "4k/64k/512k/1m 混合讀寫，約需 2 GB 可用空間"))
                    .value(true)
                    .bind("optDisk")
                    .build(),
                UiNode::switch("opt_network", pick_zh_tw(lang, "Network speed (iperf3)", "网络速度 (iperf3)", "網路速度 (iperf3)"))
                    .subtitle(pick_zh_tw(lang, "Bandwidth tests against public iperf3 servers", "对公共 iperf3 节点进行带宽测试", "對公共 iperf3 節點進行頻寬測試"))
                    .value(true)
                    .bind("optNetwork")
                    .build(),
                UiNode::switch("opt_reduced", pick_zh_tw(lang, "Reduced network (3 locations)", "精简网络测试（3 个节点）", "精簡網路測試（3 個節點）"))
                    .subtitle(pick_zh_tw(lang, "Tests 3 locations instead of 7 to save egress traffic", "仅测试 3 个节点（而非 7 个）以节省流量", "僅測試 3 個節點（而非 7 個）以節省流量"))
                    .value(true)
                    .bind("optReducedNetwork")
                    .build(),
                UiNode::switch("opt_cpu", pick_zh_tw(lang, "CPU Geekbench", "CPU Geekbench", "CPU Geekbench"))
                    .subtitle(pick_zh_tw(lang, "Downloads proprietary binary and publishes to browser.geekbench.com", "下载闭源测试程序并发布结果至 browser.geekbench.com", "下載閉源測試程式並發布結果至 browser.geekbench.com"))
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
                .label(pick_zh_tw(lang, "Geekbench version", "Geekbench 版本", "Geekbench 版本"))
                .value("v6")
                .bind("optGbVersion")
                .build(),
                UiNode::switch("opt_ip_info", pick_zh_tw(lang, "IP lookup (ip-api.com)", "IP 查询 (ip-api.com)", "IP 查詢 (ip-api.com)"))
                    .subtitle(pick_zh_tw(lang, "Sends host public IP over plaintext HTTP", "通过明文 HTTP 发送主机公网 IP", "透過明文 HTTP 傳送主機公網 IP"))
                    .bind("optIpInfo")
                    .build(),
                UiNode::switch("opt_precompiled", pick_zh_tw(lang, "Prefer precompiled binaries (-b)", "优先使用预编译程序 (-b)", "優先使用預編譯程式 (-b)"))
                    .subtitle(pick_zh_tw(lang, "Fetch fio/iperf3 binaries from GitHub instead of system packages", "从 GitHub 获取 fio/iperf3 而非系统软件包", "從 GitHub 取得 fio/iperf3 而非系統套件"))
                    .bind("optPrecompiled")
                    .build(),
                UiNode::input("opt_work_dir")
                    .label(pick_zh_tw(lang, "Working directory (optional)", "工作目录（可选）", "工作目錄（選填）"))
                    .placeholder(pick_zh_tw(lang, "$HOME (or e.g. /mnt/data to test another disk)", "$HOME（或如 /mnt/data 以测试其他磁盘）", "$HOME（或如 /mnt/data 以測試其他磁碟）"))
                    .bind("optWorkDir")
                    .build(),
                UiNode::text(match lang {
                    Lang::Zh => format!("内置 YABS {UPSTREAM_VERSION} ({UPSTREAM_URL})。通过 setsid 后台运行，关闭页面不会中断。"),
                    Lang::ZhTw => format!("內建 YABS {UPSTREAM_VERSION} ({UPSTREAM_URL})。透過 setsid 背景執行，關閉頁面不會中斷。"),
                    _ => format!("Vendored YABS {UPSTREAM_VERSION} ({UPSTREAM_URL}). Runs detached via setsid so closing this page will not interrupt it."),
                })
                .style("caption")
                .tone(UiTone::Neutral)
                .build(),
            ],
        ),
    )
    .submit(
        pick_zh_tw(lang, "Start YABS", "启动 YABS", "啟動 YABS"),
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
        pick_zh_tw(lang, "Benchmark Result", "测试结果", "測試結果"),
        UiNode::column(
            10.0,
            vec![
                UiNode::kv_bound(pick_zh_tw(lang, "Run ID", "运行 ID", "執行 ID"), "detailId", true),
                UiNode::kv_bound(pick_zh_tw(lang, "Status", "状态", "狀態"), "detailStatus", false),
                UiNode::kv_bound(pick_zh_tw(lang, "Started", "开始时间", "開始時間"), "detailStarted", false),
                UiNode::kv_bound(pick_zh_tw(lang, "System", "系统", "系統"), "detailSystem", false),
                UiNode::text_bound("detailMarkdown")
                    .style("body")
                    .monospace(true)
                    .build(),
                UiNode::row(
                    8.0,
                    vec![
                        UiNode::button(
                            "copy_md_btn",
                            pick_zh_tw(lang, "Copy Markdown", "复制 Markdown", "複製 Markdown"),
                        )
                        .icon("copy")
                        .action(UiActionSpec::copy("{{detailMarkdown}}"))
                        .build(),
                        UiNode::button(
                            "copy_json_btn",
                            pick_zh_tw(lang, "Copy JSON", "复制 JSON", "複製 JSON"),
                        )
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
        pick_zh_tw(lang, "Compare Runs", "结果对比", "結果對比"),
        UiNode::column(
            10.0,
            vec![
                UiNode::text_bound("compareMarkdown")
                    .style("body")
                    .monospace(true)
                    .build(),
                UiNode::button(
                    "copy_cmp_btn",
                    pick_zh_tw(lang, "Copy Comparison", "复制对比结果", "複製對比結果"),
                )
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
        .state("statusText", json!(pick_zh_tw(lang, "Idle", "空闲", "閒置")))
        .state("statusSubText", json!(format!("YABS {UPSTREAM_VERSION}")))
        .state("runsCountText", json!("0"))
        .state(
            "completedDeltaText",
            json!(pick_zh_tw(lang, "0 completed", "0 次已完成", "0 次已完成")),
        )
        .state("latestMetricText", json!("—"))
        .state(
            "latestSubText",
            json!(pick_zh_tw(lang, "No completed runs", "暂无已完成记录", "尚無已完成紀錄")),
        )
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
        .state(
            "compareMarkdown",
            json!(pick_zh_tw(
                lang,
                "Run at least two completed benchmarks to compare them.",
                "请至少完成两次基准测试后再进行对比。",
                "請至少完成兩次基準測試後再進行對比。",
            )),
        )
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
            pick_zh_tw(lang, "Compare Latest Two", "对比最近两次", "對比最近兩次"),
            "compare",
            UiActionSpec::remote("open_compare"),
        ))
        .header_action(UiHeaderAction::new(
            "refresh",
            pick_zh_tw(lang, "Refresh", "刷新", "重新整理"),
            "refresh",
            UiActionSpec::remote("load"),
        ))
        .fab(UiFabSpec::new(
            pick_zh_tw(lang, "New Run", "新建运行", "新增執行"),
            "add",
            UiActionSpec::remote("open_start"),
        ))
        .init_action("load")
        .refresh_action("load")
        .poll(5_000, "poll")
}

fn options_summary(opts: &BenchOptions, lang: Lang) -> String {
    let mut parts = Vec::new();
    if opts.disk {
        parts.push(pick_zh_tw(lang, "Disk (fio)", "磁盘 (fio)", "磁碟 (fio)").to_string());
    }
    if opts.network {
        parts.push(
            if opts.reduced_network {
                pick_zh_tw(lang, "Net (3 loc)", "网络 (3 节点)", "網路 (3 節點)")
            } else {
                pick_zh_tw(lang, "Net (7 loc)", "网络 (7 节点)", "網路 (7 節點)")
            }
            .to_string(),
        );
    }
    if opts.cpu {
        parts.push(format!("GB{}", opts.geekbench_version.digit()));
    }
    if parts.is_empty() {
        pick_zh_tw(lang, "System info only", "仅系统信息", "僅系統資訊").to_string()
    } else {
        parts.join(" · ")
    }
}

fn run_summary_line(run: &BenchRunRecord, lang: Lang) -> String {
    if let Some(p) = run.parsed() {
        let headline = p.headline();
        if headline == "System info collected" {
            return pick_zh_tw(lang, "System info collected", "已收集系统信息", "已收集系統資訊")
                .to_string();
        }
        return headline;
    }
    if !run.error.is_empty() {
        return match lang {
            Lang::Zh => format!("错误: {}", run.error),
            Lang::ZhTw => format!("錯誤: {}", run.error),
            _ => format!("Error: {}", run.error),
        };
    }
    options_summary(&run.options, lang)
}

fn status_label(status: &str, lang: Lang) -> &str {
    match status {
        "running" => pick_zh_tw(lang, "Running", "运行中", "執行中"),
        "completed" => pick_zh_tw(lang, "Completed", "已完成", "已完成"),
        "failed" => pick_zh_tw(lang, "Failed", "失败", "失敗"),
        "cancelled" => pick_zh_tw(lang, "Cancelled", "已取消", "已取消"),
        other => other,
    }
}

pub fn run_markdown(run: &BenchRunRecord, lang: Lang) -> String {
    if let Some(p) = run.parsed() {
        return p.to_markdown(&run.started_at);
    }
    let note = if !run.error.is_empty() {
        match lang {
            Lang::Zh => format!("运行出错：`{}`。", run.error),
            Lang::ZhTw => format!("執行發生錯誤：`{}`。", run.error),
            _ => format!("Run ended with error: `{}`.", run.error),
        }
    } else {
        pick_zh_tw(
            lang,
            "No structured YABS JSON output recorded.",
            "未记录结构化 YABS JSON 输出。",
            "未記錄結構化 YABS JSON 輸出。",
        )
        .to_string()
    };
    if run.log.trim().is_empty() {
        note
    } else {
        format!("{note}\n\n```\n{}\n```", run.log.trim_end())
    }
}

pub fn build_compare_markdown(a: &BenchRunRecord, b: &BenchRunRecord, lang: Lang) -> String {
    let (Some(pa), Some(pb)) = (a.parsed(), b.parsed()) else {
        return pick_zh_tw(
            lang,
            "Both selected runs must have parsed YABS results.",
            "所选的两次运行必须都包含可解析的 YABS 结果。",
            "所選的兩次執行必須都包含可解析的 YABS 結果。",
        )
        .to_string();
    };
    let mut md = match lang {
        Lang::Zh => format!("基准: {}\n目标: {}\n\n", a.started_at, b.started_at),
        Lang::ZhTw => format!("基準: {}\n目標: {}\n\n", a.started_at, b.started_at),
        _ => format!("Baseline: {}\nTarget:   {}\n\n", a.started_at, b.started_at),
    };
    if !pa.fio.is_empty() || !pb.fio.is_empty() {
        md.push_str(pick_zh_tw(
            lang,
            "Disk (fio Total)\n",
            "磁盘 (fio 总计)\n",
            "磁碟 (fio 總計)\n",
        ));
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
                pick_zh_tw(lang, "Single", "单核", "單核"),
                format_delta(sa as f64, sb as f64)
            ));
        }
        if let (Some(ma), Some(mb)) = (ga.multi, gb.multi) {
            md.push_str(&format!(
                "  {}:  {ma} -> {mb} ({})\n",
                pick_zh_tw(lang, "Multi", "多核", "多核"),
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
    let active = runs.iter().find(|r| r.status == "running");
    let completed: Vec<&BenchRunRecord> = runs.iter().filter(|r| r.status == "completed").collect();

    let (status_text, status_sub) = if let Some(r) = active {
        (
            pick_zh_tw(lang, "Running", "运行中", "執行中").to_string(),
            options_summary(&r.options, lang),
        )
    } else {
        (
            pick_zh_tw(lang, "Idle", "空闲", "閒置").to_string(),
            format!("YABS {UPSTREAM_VERSION}"),
        )
    };

    let (latest_metric, latest_sub) = if let Some(r) = completed.first() {
        (run_summary_line(r, lang), r.started_at.clone())
    } else {
        (
            "—".to_string(),
            pick_zh_tw(lang, "No completed runs", "暂无已完成记录", "尚無已完成紀錄").to_string(),
        )
    };

    let items: Vec<Value> = runs
        .iter()
        .map(|r| {
            let parsed = r.parsed();
            let cpu = parsed.as_ref().map(|p| p.cpu_model.as_str()).unwrap_or("");
            let badge = status_label(&r.status, lang);
            let trailing = r
                .exit_code
                .map(|c| match lang {
                    Lang::Zh => format!("退出 {c}"),
                    Lang::ZhTw => format!("結束 {c}"),
                    _ => format!("exit {c}"),
                })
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
        .unwrap_or_else(|| pick_zh_tw(lang, "Starting...", "正在启动...", "正在啟動...").to_string());

    let completed_delta = match lang {
        Lang::Zh | Lang::ZhTw => format!("{} 次已完成", completed.len()),
        _ => format!("{} completed", completed.len()),
    };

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
        run_dir, start_script, validate_work_dir,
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
                        UiActionResult::new().toast(
                            UiTone::Warning,
                            pick_zh_tw(
                                lang,
                                "A benchmark is already running on this server.",
                                "此服务器上已有正在运行的基准测试。",
                                "此伺服器上已有執行中的基準測試。",
                            ),
                        )
                    } else {
                        UiActionResult::new().open_sheet("start_sheet")
                    }
                }
                "start" => {
                    let mut runs = load_runs();
                    if runs.iter().any(|r| r.status == "running") {
                        return UiActionResult::new()
                            .toast(
                                UiTone::Warning,
                                pick_zh_tw(
                                    lang,
                                    "A benchmark is already running on this server.",
                                    "此服务器上已有正在运行的基准测试。",
                                    "此伺服器上已有執行中的基準測試。",
                                ),
                            )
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
                    if let Err(msg) = validate_work_dir(&opts.work_dir) {
                        return UiActionResult::new()
                            .toast(UiTone::Danger, msg)
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    }

                    let probe = exec_stdout(&probe_script(), None)?;
                    let os_line = probe.lines().next().unwrap_or("").trim();
                    if !os_line.eq_ignore_ascii_case("Linux") {
                        let msg = match lang {
                            Lang::Zh => format!("YABS 仅支持 Linux（主机报告 '{os_line}'）。"),
                            Lang::ZhTw => format!("YABS 僅支援 Linux（主機回報 '{os_line}'）。"),
                            _ => format!("YABS requires Linux (host reported '{os_line}')."),
                        };
                        return UiActionResult::new()
                            .toast(UiTone::Danger, msg)
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    }

                    if !probe.lines().any(|l| l.trim() == BASH_PRESENT) {
                        return UiActionResult::new()
                            .toast(
                                UiTone::Danger,
                                pick_zh_tw(
                                    lang,
                                    "YABS requires bash, which is not installed on this host (for example, install bash on Alpine).",
                                    "YABS 需要 bash，当前主机未安装 bash（如 Alpine 请先安装 bash）。",
                                    "YABS 需要 bash，目前主機未安裝 bash（例如 Alpine 請先安裝 bash）。",
                                ),
                            )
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
                    let started_msg = match lang {
                        Lang::Zh => format!("基准测试已启动（约 {} 分钟）", est.minutes),
                        Lang::ZhTw => format!("基準測試已啟動（約 {} 分鐘）", est.minutes),
                        _ => format!("Benchmark started (~{} min)", est.minutes),
                    };
                    build_state_patch(&next_runs, None, lang)
                        .close_sheet()
                        .toast(UiTone::Success, started_msg)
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
                                .toast(
                                    UiTone::Danger,
                                    pick_zh_tw(
                                        lang,
                                        "Failed to confirm benchmark stop; run directory was kept.",
                                        "未能确认基准测试已停止，已保留运行目录。",
                                        "未能確認基準測試已停止，已保留執行目錄。",
                                    ),
                                )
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
                        build_state_patch(&runs, None, lang).toast(
                            UiTone::Warning,
                            pick_zh_tw(lang, "Benchmark stopped.", "基准测试已停止。", "基準測試已停止。"),
                        )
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
                        .toast(
                            UiTone::Success,
                            pick_zh_tw(
                                lang,
                                "Markdown copied to clipboard.",
                                "Markdown 已复制到剪贴板。",
                                "Markdown 已複製到剪貼簿。",
                            ),
                        )
                }
                "copy_detail_json" => {
                    let raw = str_field(&payload, "detailJson");
                    if raw.is_empty() {
                        UiActionResult::new().toast(
                            UiTone::Warning,
                            pick_zh_tw(
                                lang,
                                "No JSON output available.",
                                "暂无可用的 JSON 输出。",
                                "暫無可用的 JSON 輸出。",
                            ),
                        )
                    } else {
                        UiActionResult::new()
                            .copy(cap_log(raw, MAX_COPY_BYTES))
                            .toast(
                                UiTone::Success,
                                pick_zh_tw(
                                    lang,
                                    "Raw YABS JSON copied to clipboard.",
                                    "原始 YABS JSON 已复制到剪贴板。",
                                    "原始 YABS JSON 已複製到剪貼簿。",
                                ),
                            )
                    }
                }
                "delete_run" => {
                    let id = str_field(&payload, "id");
                    let mut runs = load_runs();
                    if let Some(pos) = runs.iter().position(|r| r.id == id) {
                        if runs[pos].status == "running" {
                            return Err(Error::FailedPrecondition(
                                pick_zh_tw(
                                    lang,
                                    "Stop the running benchmark before deleting it.",
                                    "请先停止正在运行的基准测试再删除。",
                                    "請先停止執行中的基準測試再刪除。",
                                )
                                .into(),
                            ));
                        }
                        let run = runs.remove(pos);
                        if let Some(clean_cmd) = cleanup_script(&run.run_dir, &run.id) {
                            let _ = shell::exec(&clean_cmd, None);
                        }
                        save_runs(&mut runs)?;
                    }
                    build_state_patch(&runs, None, lang).toast(
                        UiTone::Success,
                        pick_zh_tw(
                            lang,
                            "Benchmark run deleted.",
                            "基准测试记录已删除。",
                            "基準測試紀錄已刪除。",
                        ),
                    )
                }
                "open_compare" => {
                    let runs = load_runs();
                    let completed: Vec<&BenchRunRecord> = runs
                        .iter()
                        .filter(|r| r.status == "completed" && r.result_json.is_some())
                        .collect();
                    if completed.len() < 2 {
                        UiActionResult::new().toast(
                            UiTone::Info,
                            pick_zh_tw(
                                lang,
                                "At least two completed runs are required to compare.",
                                "至少需要两次已完成的运行才能对比。",
                                "至少需要兩次已完成的執行才能對比。",
                            ),
                        )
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
            let runs = load_runs();
            let active = runs.iter().find(|r| r.status == "running");
            let latest = runs.iter().find(|r| r.status == "completed");
            let (badge, tone, detail) = if let Some(r) = active {
                (
                    pick_zh_tw(lang, "Running", "运行中", "執行中").to_string(),
                    UiTone::Warning,
                    match lang {
                        Lang::Zh => format!("运行中: {}", options_summary(&r.options, lang)),
                        Lang::ZhTw => format!("執行中: {}", options_summary(&r.options, lang)),
                        _ => format!("Active: {}", options_summary(&r.options, lang)),
                    },
                )
            } else if let Some(r) = latest {
                (
                    match lang {
                        Lang::Zh => format!("{} 次运行", runs.len()),
                        Lang::ZhTw => format!("{} 次執行", runs.len()),
                        _ => format!("{} runs", runs.len()),
                    },
                    UiTone::Success,
                    match lang {
                        Lang::Zh => format!("最新: {}", run_summary_line(r, lang)),
                        Lang::ZhTw => format!("最新: {}", run_summary_line(r, lang)),
                        _ => format!("Latest: {}", run_summary_line(r, lang)),
                    },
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
    }
}
