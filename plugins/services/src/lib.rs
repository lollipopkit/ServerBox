//! Standalone `serverbox.services` plugin for ServerBox App & Monitor.
//!
//! Zero host crate dependencies (`sbm_parser` is NOT imported): service manager
//! detection, unit listing/details parsing, log parsing, and privileged action
//! execution for systemd, Procd, and OpenRC live entirely inside this
//! `wasm32-wasip2` plugin.

pub mod model;

use model::{
    ServiceAction, ServiceListing, ServiceListingNotice, ServiceManagerProbe, ServiceManagerType,
    ServiceScope, ServiceState, ServiceUnit, ServiceUnitType, format_bytes, format_short_duration,
};
use sbm_plugin_sdk::{
    UiActionResult, UiActionSpec, UiConfirmSpec, UiDerived, UiDerivedOp,
    UiItemMenuAction, UiNode, UiOption, UiPageSpec, UiSheetSpec, UiSpec, UiTone,
    i18n::{Lang, pick_zh_tw},
};
use serde_json::{Value, json};

const MAX_PREVIEW_LINES: usize = 500;
const MAX_UNITS_IN_UI: usize = 2000;

/// Truncates a string to at most `max_bytes` UTF-8 bytes with an ellipsis so
/// host validation caps (Toast <= 1024 B, RunJob.title <= 256 B) are never exceeded.
pub use sbm_plugin_sdk::text::truncate_utf8_unicode_ellipsis as truncate_utf8;

fn unit_menu_actions(lang: Lang) -> Vec<UiItemMenuAction> {
    vec![
        UiItemMenuAction::new(
            pick_zh_tw(lang, "Details", "详情", "詳情"),
            UiActionSpec::remote("inspect_unit").with_from_row("key", "key"),
        )
        .icon("visibility"),
        UiItemMenuAction::new(
            pick_zh_tw(lang, "Start", "启动", "啟動"),
            UiActionSpec::remote("unit_action")
                .with_arg("op", "start")
                .with_from_row("key", "key"),
        )
        .icon("play_arrow"),
        UiItemMenuAction::new(
            pick_zh_tw(lang, "Restart", "重启", "重新啟動"),
            UiActionSpec::remote("unit_action")
                .with_arg("op", "restart")
                .with_from_row("key", "key")
                .with_confirm(
                    UiConfirmSpec::new(
                        pick_zh_tw(lang, "Restart service", "重启服务", "重新啟動服務"),
                        pick_zh_tw(
                            lang,
                            "Restart `{{fullName}}`?",
                            "要重启 `{{fullName}}` 吗？",
                            "要重新啟動 `{{fullName}}` 嗎？",
                        ),
                    )
                    .confirm_label(pick_zh_tw(lang, "Restart", "重启", "重新啟動"))
                    .destructive(true),
                ),
        )
        .icon("refresh"),
        UiItemMenuAction::new(
            pick_zh_tw(lang, "Stop", "停止", "停止"),
            UiActionSpec::remote("unit_action")
                .with_arg("op", "stop")
                .with_from_row("key", "key")
                .with_confirm(
                    UiConfirmSpec::new(
                        pick_zh_tw(lang, "Stop service", "停止服务", "停止服務"),
                        pick_zh_tw(
                            lang,
                            "Stop `{{fullName}}`? Active connections or dependent services may be interrupted.",
                            "要停止 `{{fullName}}` 吗？活跃连接或依赖服务可能会中断。",
                            "要停止 `{{fullName}}` 嗎？作用中連線或相依服務可能會中斷。",
                        ),
                    )
                    .confirm_label(pick_zh_tw(lang, "Stop", "停止", "停止"))
                    .destructive(true),
                ),
        )
        .icon("stop")
        .destructive(true),
        UiItemMenuAction::new(
            pick_zh_tw(lang, "Status", "状态", "狀態"),
            UiActionSpec::remote("view_status").with_from_row("key", "key"),
        )
        .icon("info"),
        UiItemMenuAction::new(
            pick_zh_tw(lang, "Unit file", "单元文件", "單元檔案"),
            UiActionSpec::remote("view_definition").with_from_row("key", "key"),
        )
        .icon("description"),
    ]
}

fn build_unit_list(id: &str, items_key: &str, lang: Lang) -> UiNode {
    UiNode::item_list(id, items_key, "key", "name")
        .subtitle_field("subtitle")
        .badge_field("stateBadge")
        .tag_field("tag")
        .meta_field("meta")
        .row_action(UiActionSpec::remote("inspect_unit").with_from_row("key", "key"))
        .menu_actions(unit_menu_actions(lang))
        .build()
}

fn detail_action_button(
    id: &str,
    label: &str,
    icon: &str,
    op: &str,
    primary: bool,
    destructive: bool,
    confirm: Option<UiConfirmSpec>,
) -> UiNode {
    let mut act = UiActionSpec::remote("unit_action")
        .with_arg("op", op)
        .with_arg("fromDetail", true)
        .with_send_keys(["detailKey"]);
    if let Some(c) = confirm {
        act = act.with_confirm(c);
    }
    UiNode::button(id, label)
        .icon(icon)
        .primary(primary)
        .destructive(destructive)
        .action(act)
        .build()
}

pub fn build_spec(lang: Lang) -> UiSpec {
    let root = UiNode::column(
        10.0,
        vec![
            UiNode::row_between(
                8.0,
                vec![
                    UiNode::badge_bound("managerLabel")
                        .icon("settings_applications")
                        .tone(UiTone::Primary)
                        .build(),
                    UiNode::text_bound("summaryText").style("caption").build(),
                ],
            ),
            UiNode::cond("unsupportedText")
                .truthy(true)
                .then(vec![
                    UiNode::empty_builder(pick_zh_tw(
                        lang,
                        "Service manager unsupported",
                        "不支持的服务管理器",
                        "不支援的服務管理程式",
                    ))
                    .subtitle_key("unsupportedText")
                    .icon("settings_applications")
                    .build(),
                ])
                .otherwise(vec![
                    UiNode::cond("noticeTitle")
                        .truthy(true)
                        .then(vec![
                            UiNode::banner(pick_zh_tw(lang, "Notice", "提示", "提示"))
                                .icon("info")
                                .title_key("noticeTitle")
                                .trailing_key("noticeDetail")
                                .tone(UiTone::Info)
                                .build(),
                        ])
                        .build(),
                    UiNode::cond("hasUserScope")
                        .equals(json!(true))
                        .then(vec![
                            UiNode::tabs(
                                "scope_tabs",
                                vec![
                                    UiOption::new("all", pick_zh_tw(lang, "All", "全部", "全部")),
                                    UiOption::new(
                                        "system",
                                        pick_zh_tw(lang, "System", "系统", "系統"),
                                    ),
                                    UiOption::new(
                                        "user",
                                        pick_zh_tw(lang, "User", "用户", "使用者"),
                                    ),
                                ],
                            )
                            .selected("all")
                            .bind("scopeFilter")
                            .build(),
                        ])
                        .build(),
                    UiNode::search_bar(
                        "search",
                        "search",
                        pick_zh_tw(lang, "Filter services...", "筛选服务...", "篩選服務..."),
                    ),
                    UiNode::chip_group(
                        "status_filter",
                        vec![
                            UiOption::new("all", pick_zh_tw(lang, "All", "全部", "全部")),
                            UiOption::new("failed", pick_zh_tw(lang, "Failed", "失败", "失敗")),
                            UiOption::new("running", pick_zh_tw(lang, "Running", "运行中", "執行中")),
                            UiOption::new("stopped", pick_zh_tw(lang, "Stopped", "已停止", "已停止")),
                            UiOption::new("disabled", pick_zh_tw(lang, "Disabled", "已禁用", "已停用")),
                        ],
                    )
                    .selected(["all"])
                    .bind("statusFilter")
                    .build(),
                    UiNode::cond("visibleCount")
                        .truthy(false)
                        .then(vec![UiNode::empty(
                            pick_zh_tw(lang, "No matching services", "无匹配服务", "無符合的服務"),
                            Some("settings_applications"),
                        )])
                        .build(),
                    UiNode::cond("attentionCount")
                        .truthy(true)
                        .then(vec![
                            UiNode::section_header_bound(
                                pick_zh_tw(lang, "Needs attention", "需要关注", "需要關注"),
                                "attentionCount",
                            ),
                            build_unit_list("attention_units", "attentionUnits", lang),
                        ])
                        .build(),
                    UiNode::cond("normalCount")
                        .truthy(true)
                        .then(vec![
                            UiNode::section_header_bound(
                                pick_zh_tw(lang, "Services", "服务", "服務"),
                                "normalCount",
                            ),
                            build_unit_list("normal_units", "normalUnits", lang),
                        ])
                        .build(),
                ])
                .build(),
        ],
    );

    let detail_page = UiPageSpec::new(
        pick_zh_tw(lang, "Service", "服务", "服務"),
        UiNode::column(
            12.0,
            vec![
                UiNode::card_builder(vec![UiNode::column(
                    6.0,
                    vec![
                        UiNode::text_bound("detailFullName")
                            .style("title")
                            .monospace(true)
                            .build(),
                        UiNode::cond("detailDescription")
                            .truthy(true)
                            .then(vec![
                                UiNode::text_bound("detailDescription")
                                    .style("caption")
                                    .build(),
                            ])
                            .build(),
                        UiNode::text_bound("detailStateLine")
                            .style("caption")
                            .tone(UiTone::Primary)
                            .build(),
                    ],
                )])
                .build(),
                UiNode::cond("detailProblem")
                    .truthy(true)
                    .then(vec![
                        UiNode::banner(pick_zh_tw(lang, "Failed", "失败", "失敗"))
                            .icon("error")
                            .title_key("detailProblem")
                            .trailing_key("detailSince")
                            .tone(UiTone::Danger)
                            .build(),
                    ])
                    .build(),
                UiNode::row(
                    8.0,
                    vec![
                        UiNode::cond("detailCanStart")
                            .equals(json!(true))
                            .then(vec![detail_action_button(
                                "btn_start",
                                pick_zh_tw(lang, "Start", "启动", "啟動"),
                                "play_arrow",
                                "start",
                                true,
                                false,
                                None,
                            )])
                            .build(),
                        UiNode::cond("detailCanRestart")
                            .equals(json!(true))
                            .then(vec![detail_action_button(
                                "btn_restart",
                                pick_zh_tw(lang, "Restart", "重启", "重新啟動"),
                                "refresh",
                                "restart",
                                true,
                                false,
                                Some(
                                    UiConfirmSpec::new(
                                        pick_zh_tw(
                                            lang,
                                            "Restart service",
                                            "重启服务",
                                            "重新啟動服務",
                                        ),
                                        pick_zh_tw(
                                            lang,
                                            "Restart this service now?",
                                            "立即重启此服务？",
                                            "立即重新啟動此服務？",
                                        ),
                                    )
                                    .confirm_label(pick_zh_tw(
                                        lang,
                                        "Restart",
                                        "重启",
                                        "重新啟動",
                                    ))
                                    .destructive(true),
                                ),
                            )])
                            .build(),
                        UiNode::cond("detailCanStop")
                            .equals(json!(true))
                            .then(vec![detail_action_button(
                                "btn_stop",
                                pick_zh_tw(lang, "Stop", "停止", "停止"),
                                "stop",
                                "stop",
                                false,
                                true,
                                Some(
                                    UiConfirmSpec::new(
                                        pick_zh_tw(lang, "Stop service", "停止服务", "停止服務"),
                                        pick_zh_tw(
                                            lang,
                                            "Stop this service? Dependent services or active connections may be interrupted.",
                                            "停止此服务？依赖服务或活跃连接可能会中断。",
                                            "停止此服務？相依服務或作用中連線可能會中斷。",
                                        ),
                                    )
                                    .confirm_label(pick_zh_tw(lang, "Stop", "停止", "停止"))
                                    .destructive(true),
                                ),
                            )])
                            .build(),
                        UiNode::cond("detailCanEnable")
                            .equals(json!(true))
                            .then(vec![detail_action_button(
                                "btn_enable",
                                pick_zh_tw(lang, "Enable", "启用", "啟用"),
                                "check_circle",
                                "enable",
                                false,
                                false,
                                None,
                            )])
                            .build(),
                        UiNode::cond("detailCanDisable")
                            .equals(json!(true))
                            .then(vec![detail_action_button(
                                "btn_disable",
                                pick_zh_tw(lang, "Disable", "禁用", "停用"),
                                "power_settings_new",
                                "disable",
                                false,
                                true,
                                Some(
                                    UiConfirmSpec::new(
                                        pick_zh_tw(
                                            lang,
                                            "Disable service",
                                            "禁用服务",
                                            "停用服務",
                                        ),
                                        pick_zh_tw(
                                            lang,
                                            "Disable automatic startup for this service?",
                                            "禁用此服务的开机自启？",
                                            "停用此服務的開機自啟？",
                                        ),
                                    )
                                    .confirm_label(pick_zh_tw(lang, "Disable", "禁用", "停用"))
                                    .destructive(true),
                                ),
                            )])
                            .build(),
                    ],
                ),
                UiNode::card_builder(vec![
                    UiNode::kv_bound(
                        pick_zh_tw(lang, "Startup", "启动方式", "啟動方式"),
                        "detailStartup",
                        true,
                    ),
                    UiNode::divider(),
                    UiNode::kv_bound(
                        pick_zh_tw(lang, "Type", "类型", "類型"),
                        "detailUnitType",
                        true,
                    ),
                    UiNode::divider(),
                    UiNode::kv_bound(
                        pick_zh_tw(lang, "Scope", "范围", "範圍"),
                        "detailScope",
                        true,
                    ),
                    UiNode::divider(),
                    UiNode::kv_bound(
                        pick_zh_tw(lang, "Memory", "内存", "記憶體"),
                        "detailMemory",
                        true,
                    ),
                    UiNode::cond("detailNextElapse")
                        .truthy(true)
                        .then(vec![
                            UiNode::divider(),
                            UiNode::kv_bound(
                                pick_zh_tw(lang, "Next run", "下次运行", "下次執行"),
                                "detailNextElapse",
                                true,
                            ),
                        ])
                        .build(),
                ])
                .build(),
                UiNode::row(
                    8.0,
                    vec![
                        UiNode::button(
                            "btn_view_status",
                            pick_zh_tw(lang, "Status", "状态", "狀態"),
                        )
                        .icon("info")
                        .action(
                            UiActionSpec::remote("view_status").with_send_keys(["detailKey"]),
                        )
                        .build(),
                        UiNode::button(
                            "btn_view_def",
                            pick_zh_tw(lang, "Unit file", "单元文件", "單元檔案"),
                        )
                        .icon("description")
                        .action(
                            UiActionSpec::remote("view_definition").with_send_keys(["detailKey"]),
                        )
                        .build(),
                        UiNode::cond("detailHasLogs")
                            .equals(json!(true))
                            .then(vec![
                                UiNode::button(
                                    "btn_stream_logs",
                                    pick_zh_tw(lang, "Live logs", "实时日志", "即時日誌"),
                                )
                                .icon("terminal")
                                .action(
                                    UiActionSpec::remote("stream_logs")
                                        .with_send_keys(["detailKey"]),
                                )
                                .build(),
                            ])
                            .build(),
                    ],
                ),
                UiNode::cond("detailHasLogs")
                    .equals(json!(true))
                    .then(vec![
                        UiNode::section_header(pick_zh_tw(
                            lang,
                            "Recent logs",
                            "最近日志",
                            "最近日誌",
                        )),
                        UiNode::cond("detailLogNotice")
                            .truthy(true)
                            .then(vec![
                                UiNode::banner(pick_zh_tw(
                                    lang,
                                    "Log access",
                                    "日志权限",
                                    "日誌權限",
                                ))
                                .icon("warning")
                                .title_key("detailLogNotice")
                                .tone(UiTone::Warning)
                                .build(),
                            ])
                            .build(),
                        UiNode::cond("detailLogLines")
                            .truthy(true)
                            .then(vec![UiNode::log_view_bound("detailLogLines")])
                            .otherwise(vec![
                                UiNode::cond("detailLogEmpty")
                                    .equals(json!(true))
                                    .then(vec![UiNode::empty(
                                        pick_zh_tw(
                                            lang,
                                            "No recent log entries",
                                            "暂无最近日志",
                                            "尚無最近日誌",
                                        ),
                                        Some("notes"),
                                    )])
                                    .build(),
                            ])
                            .build(),
                    ])
                    .build(),
            ],
        ),
    );

    let status_sheet = UiSheetSpec::new(
        pick_zh_tw(lang, "Unit status", "单元状态", "單元狀態"),
        UiNode::log_view_bound("previewLines"),
    );

    let definition_sheet = UiSheetSpec::new(
        pick_zh_tw(lang, "Unit file", "单元文件", "單元檔案"),
        UiNode::log_view_bound("previewLines"),
    );

    UiSpec::new(root)
        .state("managerLabel", pick_zh_tw(lang, "Services", "服务", "服務"))
        .state("summaryText", "")
        .state("unsupportedText", "")
        .state("noticeTitle", "")
        .state("noticeDetail", "")
        .state("hasUserScope", false)
        .state("scopeFilter", "all")
        .state("statusFilter", "all")
        .state("search", "")
        .state("units", json!([]))
        .state("detailKey", "")
        .state("detailFullName", "")
        .state("detailDescription", "")
        .state("detailStateLine", "")
        .state("detailProblem", "")
        .state("detailSince", "")
        .state("detailStartup", "—")
        .state("detailUnitType", unit_type_label(ServiceUnitType::Service, lang))
        .state("detailScope", scope_label(ServiceScope::System, lang))
        .state("detailMemory", "—")
        .state("detailNextElapse", "")
        .state("detailCanStart", false)
        .state("detailCanStop", false)
        .state("detailCanRestart", false)
        .state("detailCanEnable", false)
        .state("detailCanDisable", false)
        .state("detailHasLogs", false)
        .state("detailLogNotice", "")
        .state("detailLogEmpty", true)
        .state("detailLogLines", json!([]))
        .state("previewLines", json!([]))
        .derived(
            UiDerived::new("scopedUnits", "units").op(
                UiDerivedOp::filter_eq("scope")
                    .with_value_key("scopeFilter")
                    .with_ignore_values(["all"]),
            ),
        )
        .derived(
            UiDerived::new("searchedUnits", "scopedUnits").op(UiDerivedOp::search(
                "search",
                ["name", "fullName", "subtitle", "startup"],
            )),
        )
        .derived(
            UiDerived::new("stateFilteredUnits", "searchedUnits").op(
                UiDerivedOp::filter_eq("state")
                    .with_value_key("statusFilter")
                    .with_ignore_values(["all", "disabled"]),
            ),
        )
        .derived(
            UiDerived::new("visibleUnits", "stateFilteredUnits").op(
                UiDerivedOp::filter_eq("disabledFilter")
                    .with_value_key("statusFilter")
                    .with_ignore_values(["all", "failed", "running", "stopped"]),
            ),
        )
        .derived(
            UiDerived::new("attentionUnits", "visibleUnits")
                .op(UiDerivedOp::filter_eq("needsAttention").with_value("true")),
        )
        .derived(
            UiDerived::new("normalUnits", "visibleUnits")
                .op(UiDerivedOp::filter_eq("needsAttention").with_value("false")),
        )
        .derived(UiDerived::new("attentionCount", "attentionUnits").op(UiDerivedOp::count()))
        .derived(UiDerived::new("normalCount", "normalUnits").op(UiDerivedOp::count()))
        .derived(UiDerived::new("visibleCount", "visibleUnits").op(UiDerivedOp::count()))
        .page("service_detail", detail_page)
        .sheet("unit_status", status_sheet)
        .sheet("unit_file", definition_sheet)
        .init_action("load")
        .refresh_action("load")
}

fn state_label(state: ServiceState, lang: Lang) -> &'static str {
    match state {
        ServiceState::Running => pick_zh_tw(lang, "Running", "运行中", "執行中"),
        ServiceState::Stopped => pick_zh_tw(lang, "Stopped", "已停止", "已停止"),
        ServiceState::Failed => pick_zh_tw(lang, "Failed", "失败", "失敗"),
        ServiceState::Starting => pick_zh_tw(lang, "Starting", "启动中", "啟動中"),
        ServiceState::Stopping => pick_zh_tw(lang, "Stopping", "停止中", "停止中"),
        ServiceState::Unknown => pick_zh_tw(lang, "Unknown", "未知", "未知"),
    }
}

#[cfg(target_arch = "wasm32")]
fn action_past_label(action: ServiceAction, lang: Lang) -> &'static str {
    match action {
        ServiceAction::Start => pick_zh_tw(lang, "Started", "已启动", "已啟動"),
        ServiceAction::Stop => pick_zh_tw(lang, "Stopped", "已停止", "已停止"),
        ServiceAction::Restart => pick_zh_tw(lang, "Restarted", "已重启", "已重新啟動"),
        ServiceAction::Enable => pick_zh_tw(lang, "Enabled", "已启用", "已啟用"),
        ServiceAction::Disable => pick_zh_tw(lang, "Disabled", "已禁用", "已停用"),
    }
}

fn scope_label(scope: ServiceScope, lang: Lang) -> &'static str {
    match scope {
        ServiceScope::System => pick_zh_tw(lang, "system", "系统", "系統"),
        ServiceScope::User => pick_zh_tw(lang, "user", "用户", "使用者"),
    }
}

fn unit_type_label(ty: ServiceUnitType, lang: Lang) -> &'static str {
    match ty {
        ServiceUnitType::Service => pick_zh_tw(lang, "service", "服务", "服務"),
        ServiceUnitType::Socket => pick_zh_tw(lang, "socket", "套接字", "通訊端"),
        ServiceUnitType::Mount => pick_zh_tw(lang, "mount", "挂载", "掛載"),
        ServiceUnitType::Timer => pick_zh_tw(lang, "timer", "定时器", "計時器"),
    }
}

fn startup_label(startup: &str, lang: Lang) -> &str {
    match startup {
        "enabled" => pick_zh_tw(lang, "enabled", "已启用", "已啟用"),
        "disabled" => pick_zh_tw(lang, "disabled", "已禁用", "已停用"),
        other => other,
    }
}

fn problem_line_localized(unit: &ServiceUnit, lang: Lang) -> Option<String> {
    if unit.state != ServiceState::Failed {
        return None;
    }
    match (unit.result.as_deref(), unit.exit_status) {
        (Some("exit-code"), Some(code)) => Some(match lang {
            Lang::Zh => format!("已退出，状态码 {code}"),
            Lang::ZhTw => format!("已結束，狀態碼 {code}"),
            _ => format!("Exited with status {code}"),
        }),
        (Some(res), _) if !res.is_empty() => Some(match lang {
            Lang::Zh => format!("失败 ({res})"),
            Lang::ZhTw => format!("失敗 ({res})"),
            _ => format!("Failed ({res})"),
        }),
        _ => Some(pick_zh_tw(lang, "Failed", "失败", "失敗").to_string()),
    }
}

fn format_since_localized(
    unit: &ServiceUnit,
    sampled_at_millis: Option<i64>,
    lang: Lang,
) -> Option<String> {
    let (since, now) = (unit.since_millis?, sampled_at_millis?);
    let diff = now.saturating_sub(since);
    if diff < 0 {
        return None;
    }
    let dur = format_short_duration(diff);
    match unit.state {
        ServiceState::Running => Some(match lang {
            Lang::Zh => format!("已运行 {dur}"),
            Lang::ZhTw => format!("已執行 {dur}"),
            _ => format!("up {dur}"),
        }),
        ServiceState::Failed | ServiceState::Stopped => Some(match lang {
            Lang::Zh => format!("{dur} 前停止"),
            Lang::ZhTw => format!("{dur} 前停止"),
            _ => format!("stopped {dur} ago"),
        }),
        ServiceState::Starting | ServiceState::Stopping => Some(dur),
        ServiceState::Unknown => None,
    }
}

fn format_next_elapse_localized(
    unit: &ServiceUnit,
    sampled_at_millis: Option<i64>,
    lang: Lang,
) -> Option<String> {
    let (next, now) = (unit.next_elapse_millis?, sampled_at_millis?);
    let diff = next.saturating_sub(now);
    if diff <= 0 {
        Some(pick_zh_tw(lang, "due", "即将执行", "即將執行").to_string())
    } else {
        let dur = format_short_duration(diff);
        Some(match lang {
            Lang::Zh => format!("{dur} 后"),
            Lang::ZhTw => format!("{dur} 後"),
            _ => format!("in {dur}"),
        })
    }
}

pub fn unit_to_row(
    unit: &ServiceUnit,
    sampled_at_millis: Option<i64>,
    show_scope: bool,
    lang: Lang,
) -> Value {
    let subtitle = problem_line_localized(unit, lang)
        .or_else(|| unit.description.clone())
        .or_else(|| unit.sub_state.clone())
        .unwrap_or_else(|| unit.full_name.clone());

    let mut tag_parts = Vec::new();
    if show_scope && unit.scope == ServiceScope::User {
        tag_parts.push(scope_label(unit.scope, lang));
    }
    if unit.unit_type != ServiceUnitType::Service {
        tag_parts.push(unit_type_label(unit.unit_type, lang));
    }
    if let Some(startup) = unit.startup() {
        tag_parts.push(startup_label(startup, lang));
    }
    let tag = tag_parts.join(" · ");

    let mut meta_parts = Vec::new();
    if let Some(bytes) = unit.memory_bytes {
        meta_parts.push(format_bytes(bytes));
    }
    if let Some(next) = format_next_elapse_localized(unit, sampled_at_millis, lang) {
        meta_parts.push(next);
    } else if let Some(since) = format_since_localized(unit, sampled_at_millis, lang) {
        meta_parts.push(since);
    }
    let meta = meta_parts.join(" · ");

    json!({
        "key": unit.key(),
        "name": unit.name,
        "fullName": unit.full_name,
        "scope": unit.scope.as_str(),
        "state": unit.state.as_str(),
        "stateBadge": state_label(unit.state, lang),
        "needsAttention": if unit.needs_attention { "true" } else { "false" },
        "disabledFilter": if unit.enabled == Some(false) { "disabled" } else { "" },
        "subtitle": subtitle,
        "tag": tag,
        "meta": meta,
        "startup": unit.startup().unwrap_or(""),
    })
}

pub fn build_listing_patch(
    probe: &ServiceManagerProbe,
    manager: ServiceManagerType,
    listing: &ServiceListing,
    lang: Lang,
) -> UiActionResult {
    let total = listing.units.len();
    let running = listing.units.iter().filter(|u| u.state == ServiceState::Running).count();
    let failed = listing.units.iter().filter(|u| u.state == ServiceState::Failed).count();
    let summary = match (failed > 0, lang) {
        (true, Lang::Zh) => format!("{running} 运行中 · {failed} 失败 · 共 {total}"),
        (true, Lang::ZhTw) => format!("{running} 執行中 · {failed} 失敗 · 共 {total}"),
        (true, _) => format!("{running} running · {failed} failed · {total} total"),
        (false, Lang::Zh) => format!("{running} 运行中 · 共 {total}"),
        (false, Lang::ZhTw) => format!("{running} 執行中 · 共 {total}"),
        (false, _) => format!("{running} running · {total} total"),
    };

    let (mut notice_title, mut notice_detail) = match listing.notice {
        Some(ServiceListingNotice::UserScopeUnavailable) => (
            pick_zh_tw(
                lang,
                "User scope unavailable (system units shown)",
                "用户级服务不可用（仅显示系统单元）",
                "使用者層級服務無法使用（僅顯示系統單元）",
            )
            .to_string(),
            listing.detail.clone().unwrap_or_default(),
        ),
        Some(ServiceListingNotice::DetailsUnavailable) => (
            pick_zh_tw(
                lang,
                "Some service details are unavailable",
                "部分服务详情不可用",
                "部分服務詳情無法使用",
            )
            .to_string(),
            listing.detail.clone().unwrap_or_default(),
        ),
        None => (String::new(), String::new()),
    };

    if total > MAX_UNITS_IN_UI {
        let trunc = match lang {
            Lang::Zh => format!("仅显示前 {MAX_UNITS_IN_UI} / {total} 个单元。"),
            Lang::ZhTw => format!("僅顯示前 {MAX_UNITS_IN_UI} / {total} 個單元。"),
            _ => format!("Showing first {MAX_UNITS_IN_UI} of {total} units."),
        };
        if notice_title.is_empty() {
            notice_title = trunc;
        } else if notice_detail.is_empty() {
            notice_detail = trunc;
        } else {
            notice_detail = format!("{notice_detail}\n{trunc}");
        }
    }

    let show_scope = manager.supports_user_scope();
    let rows: Vec<Value> = listing
        .units
        .iter()
        .take(MAX_UNITS_IN_UI)
        .map(|u| unit_to_row(u, listing.sampled_at_for(u.scope), show_scope, lang))
        .collect();

    let manager_label = {
        let desc = probe.description();
        if desc.is_empty() { manager.display_name().to_string() } else { desc }
    };

    let mut res = UiActionResult::new()
        .set("managerLabel", manager_label)
        .set("summaryText", summary)
        .set("unsupportedText", "")
        .set("noticeTitle", notice_title)
        .set("noticeDetail", notice_detail)
        .set("hasUserScope", show_scope)
        .set("units", Value::Array(rows));

    if !show_scope || listing.notice == Some(ServiceListingNotice::UserScopeUnavailable) {
        res = res.set("scopeFilter", "all");
    }
    res
}

pub fn apply_detail_patch(
    mut res: UiActionResult,
    manager: ServiceManagerType,
    unit: &ServiceUnit,
    sampled_at_millis: Option<i64>,
    log: Option<&model::ServiceLog>,
    log_error: Option<&str>,
    lang: Lang,
) -> UiActionResult {
    let since_label = format_since_localized(unit, sampled_at_millis, lang).unwrap_or_default();
    let badge = state_label(unit.state, lang);
    let mut state_parts = vec![badge.to_string()];
    if let Some(sub) = unit.sub_state.as_deref()
        && !sub.is_empty()
        && !sub.eq_ignore_ascii_case(unit.state.badge_label())
        && !sub.eq_ignore_ascii_case(badge)
    {
        state_parts.push(sub.to_string());
    }
    if !since_label.is_empty() {
        state_parts.push(since_label.clone());
    }

    let has_logs = manager.supports_logs() && (log.is_some() || log_error.is_some());
    let (log_lines, log_notice, log_empty) = if let Some(err) = log_error {
        let prefix = pick_zh_tw(
            lang,
            "Could not read recent logs:",
            "无法读取最近日志：",
            "無法讀取最近日誌：",
        );
        (
            Vec::new(),
            truncate_utf8(&format!("{prefix} {err}"), 512),
            false,
        )
    } else {
        match log {
            Some(l) if l.unreadable => (
                Vec::new(),
                pick_zh_tw(
                    lang,
                    "Insufficient permissions to read journald logs for this unit.",
                    "权限不足，无法读取此单元的 journald 日志。",
                    "權限不足，無法讀取此單元的 journald 日誌。",
                )
                .to_string(),
                false,
            ),
            Some(l) => {
                let lines: Vec<String> = l
                    .lines
                    .iter()
                    .take(MAX_PREVIEW_LINES)
                    .map(|line| line.format_display())
                    .collect();
                let empty = lines.is_empty();
                (lines, String::new(), empty)
            }
            None => (Vec::new(), String::new(), false),
        }
    };

    res = res
        .set("detailKey", unit.key())
        .set("detailFullName", unit.full_name.clone())
        .set("detailDescription", unit.description.clone().unwrap_or_default())
        .set("detailStateLine", state_parts.join(" · "))
        .set("detailProblem", problem_line_localized(unit, lang).unwrap_or_default())
        .set("detailSince", since_label)
        .set(
            "detailStartup",
            unit.startup().map(|s| startup_label(s, lang)).unwrap_or("—"),
        )
        .set("detailUnitType", unit_type_label(unit.unit_type, lang))
        .set("detailScope", scope_label(unit.scope, lang))
        .set(
            "detailMemory",
            unit.memory_bytes.map(format_bytes).unwrap_or_else(|| "—".into()),
        )
        .set(
            "detailNextElapse",
            format_next_elapse_localized(unit, sampled_at_millis, lang).unwrap_or_default(),
        )
        .set("detailCanStart", unit.actions.contains(&ServiceAction::Start))
        .set("detailCanStop", unit.actions.contains(&ServiceAction::Stop))
        .set("detailCanRestart", unit.actions.contains(&ServiceAction::Restart))
        .set("detailCanEnable", unit.actions.contains(&ServiceAction::Enable))
        .set("detailCanDisable", unit.actions.contains(&ServiceAction::Disable))
        .set("detailHasLogs", has_logs)
        .set("detailLogNotice", log_notice)
        .set("detailLogEmpty", log_empty)
        .set("detailLogLines", json!(log_lines));
    res
}

#[cfg(target_arch = "wasm32")]
mod guest {
    use super::*;
    use model::{
        CommandOutput, DETECT_SCRIPT, OPENRC_CATALOG_SCRIPT, OPENRC_STARTUP_COMMAND,
        OPENRC_STATUS_COMMAND, OpenRcOutputs, PROCD_CATALOG_SCRIPT, PROCD_STATUS_COMMAND,
        ProcdOutputs, ServiceLog, SystemdOutputs, parse_openrc_listing, parse_probe,
        parse_procd_listing, parse_recent_log, parse_systemd_listing,
    };

    const RECENT_LOG_LINES: u32 = 50;

    wit_bindgen::generate!({
        world: "serverbox:services/services@0.1.0",
        path: ["../../crates/sbm_app_runtime/wit", "wit"],
        generate_all,
    });

    use exports::serverbox::services::api::Guest as ApiGuest;
    use exports::serverbox::services::jobs::Guest as JobsGuest;
    use exports::sbm::app::ui::Guest as UiGuest;
    use sbm::app::job;
    use sbm::app::root;
    use sbm::app::shell;
    use sbm::app::types::Error;

    struct ServicesPlugin;

    fn exec_cmd(cmd: &str) -> Result<CommandOutput, Error> {
        let out = shell::exec(cmd, None)?;
        Ok(CommandOutput {
            stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
            stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
            status: out.status,
        })
    }

    fn probe_manager() -> Result<ServiceManagerProbe, Error> {
        let out = exec_cmd(DETECT_SCRIPT)?;
        if !out.succeeded() && out.stdout.trim().is_empty() {
            let msg = out.combined();
            return Err(Error::Internal(if msg.is_empty() {
                format!("service manager detection exited with {}", out.status)
            } else {
                msg
            }));
        }
        Ok(parse_probe(&out.stdout))
    }

    fn exec_optional(cmd: &str) -> Result<CommandOutput, Error> {
        match exec_cmd(cmd) {
            Ok(out) => Ok(out),
            Err(err @ (Error::Cancelled | Error::PermissionDenied(_))) => Err(err),
            Err(err) => Ok(CommandOutput::failed(error_message(&err))),
        }
    }

    fn read_listing(manager: ServiceManagerType) -> Result<ServiceListing, Error> {
        match manager {
            ServiceManagerType::Systemd => {
                let sys_list = exec_cmd(&manager.list_command(ServiceScope::System).unwrap())?;
                if !sys_list.succeeded() {
                    let detail = sys_list.combined();
                    return Err(Error::Internal(if detail.is_empty() {
                        format!("systemctl list-units exited with {}", sys_list.status)
                    } else {
                        detail
                    }));
                }
                let sys_unit_files =
                    exec_optional(&manager.unit_files_command(ServiceScope::System).unwrap())?;
                let sys_details =
                    exec_optional(&manager.details_command(ServiceScope::System).unwrap())?;
                let user_list = exec_optional(&manager.list_command(ServiceScope::User).unwrap())?;
                let (user_unit_files, user_details) = if user_list.succeeded() {
                    (
                        exec_optional(&manager.unit_files_command(ServiceScope::User).unwrap())?,
                        exec_optional(&manager.details_command(ServiceScope::User).unwrap())?,
                    )
                } else {
                    (
                        CommandOutput::failed("user scope unavailable"),
                        CommandOutput::failed("user scope unavailable"),
                    )
                };
                parse_systemd_listing(&SystemdOutputs {
                    system_list: &sys_list,
                    system_unit_files: &sys_unit_files,
                    system_details: &sys_details,
                    user_list: &user_list,
                    user_unit_files: &user_unit_files,
                    user_details: &user_details,
                })
                .map_err(|e| Error::Internal(e.detail))
            }
            ServiceManagerType::Procd => {
                let catalog = exec_cmd(PROCD_CATALOG_SCRIPT)?;
                let status = exec_optional(PROCD_STATUS_COMMAND)?;
                parse_procd_listing(&ProcdOutputs { catalog: &catalog, status: &status })
                    .map_err(|e| Error::Internal(e.detail))
            }
            ServiceManagerType::Openrc => {
                let status = exec_cmd(OPENRC_STATUS_COMMAND)?;
                let catalog = exec_optional(OPENRC_CATALOG_SCRIPT)?;
                let startup = exec_optional(OPENRC_STARTUP_COMMAND)?;
                parse_openrc_listing(&OpenRcOutputs {
                    catalog: &catalog,
                    status: &status,
                    startup: &startup,
                })
                .map_err(|e| Error::Internal(e.detail))
            }
        }
    }

    fn load_supported() -> Result<(ServiceManagerProbe, Option<(ServiceManagerType, ServiceListing)>), Error> {
        let probe = probe_manager()?;
        let Some(manager) = probe.manager_type else {
            return Ok((probe, None));
        };
        let listing = read_listing(manager)?;
        Ok((probe, Some((manager, listing))))
    }

    fn require_unit<'a>(
        manager: ServiceManagerType,
        listing: &'a ServiceListing,
        key: &str,
    ) -> Result<&'a ServiceUnit, Error> {
        if key.is_empty() {
            return Err(Error::InvalidArgument("missing unit key".into()));
        }
        let unit = listing
            .units
            .iter()
            .find(|u| u.key() == key)
            .ok_or_else(|| Error::NotFound(format!("service unit `{key}` not found")))?;
        model::validate_unit_name(manager, unit)
            .map_err(|msg| Error::InvalidArgument(msg.into()))?;
        Ok(unit)
    }

    fn fetch_recent_log(
        manager: ServiceManagerType,
        unit: &ServiceUnit,
    ) -> Result<(Option<ServiceLog>, Option<String>), Error> {
        let Some(cmd) = manager.recent_log_command(unit, RECENT_LOG_LINES) else {
            return Ok((None, None));
        };
        let out = match exec_cmd(&cmd) {
            Ok(out) => out,
            Err(err @ (Error::Cancelled | Error::PermissionDenied(_))) => return Err(err),
            Err(err) => return Ok((None, Some(error_message(&err)))),
        };
        match parse_recent_log(manager, &out) {
            Some(log) => Ok((Some(log), None)),
            None if !out.succeeded() => {
                let msg = out.combined();
                Ok((
                    None,
                    Some(if msg.is_empty() {
                        format!("log reader exited with {}", out.status)
                    } else {
                        msg
                    }),
                ))
            }
            None => Ok((None, None)),
        }
    }

    fn arg_key(args: &Value) -> &str {
        args["key"]
            .as_str()
            .filter(|s| !s.is_empty())
            .or_else(|| args["detailKey"].as_str().filter(|s| !s.is_empty()))
            .unwrap_or_default()
    }

    fn lines_from_output(text: &str, empty_fallback: &str) -> Vec<String> {
        let normalized = model::normalize_newlines(text);
        let lines: Vec<String> = normalized
            .lines()
            .take(MAX_PREVIEW_LINES)
            .map(ToOwned::to_owned)
            .collect();
        if lines.is_empty() { vec![empty_fallback.to_string()] } else { lines }
    }

    fn error_message(err: &Error) -> String {
        match err {
            Error::PermissionDenied(s)
            | Error::InvalidArgument(s)
            | Error::NotFound(s)
            | Error::AlreadyExists(s)
            | Error::FailedPrecondition(s)
            | Error::ResourceExhausted(s)
            | Error::Unimplemented(s)
            | Error::Unavailable(s)
            | Error::Internal(s) => s.clone(),
            Error::DeadlineExceeded => "timed out".into(),
            Error::Cancelled => "cancelled".into(),
        }
    }

    impl ApiGuest for ServicesPlugin {
        fn list_services() -> Result<String, Error> {
            let (probe, loaded) = load_supported()?;
            let body = match loaded {
                Some((manager, listing)) => json!({
                    "available": true,
                    "manager": manager.display_name(),
                    "description": probe.description(),
                    "supportsUserScope": manager.supports_user_scope(),
                    "notice": listing.notice,
                    "detail": listing.detail,
                    "sampledAtMillis": listing.sampled_at_millis,
                    "units": listing.units,
                }),
                None => json!({
                    "available": false,
                    "detectedManager": probe.detected_name,
                    "description": probe.description(),
                    "units": [],
                }),
            };
            serde_json::to_string(&body).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    impl JobsGuest for ServicesPlugin {
        fn tail_logs(unit_key: String) -> Result<i32, Error> {
            let lang = Lang::from_tag(&sbm::app::host::locale());
            let (_, loaded) = load_supported()?;
            let Some((manager, listing)) = loaded else {
                return Err(Error::FailedPrecondition("unsupported service manager".into()));
            };
            let unit = require_unit(manager, &listing, unit_key.trim())?;
            let cmd = manager
                .follow_log_command(unit, RECENT_LOG_LINES)
                .ok_or_else(|| {
                    Error::FailedPrecondition(format!(
                        "{} does not keep per-unit logs",
                        manager.display_name()
                    ))
                })?;
            job::line(&match lang {
                Lang::Zh => format!("正在实时读取 {} 的日志...", unit.full_name),
                Lang::ZhTw => format!("正在即時讀取 {} 的日誌...", unit.full_name),
                _ => format!("Streaming logs for {}...", unit.full_name),
            });
            let status = job::run(&cmd)?;
            job::line(&match lang {
                Lang::Zh => format!("日志流已退出，状态码 {status}"),
                Lang::ZhTw => format!("日誌串流已結束，狀態碼 {status}"),
                _ => format!("Log stream exited with status {status}"),
            });
            Ok(status)
        }
    }

    impl UiGuest for ServicesPlugin {
        fn spec() -> Result<String, Error> {
            build_spec(Lang::from_tag(&sbm::app::host::locale()))
                .to_json()
                .map_err(|e| Error::Internal(e.to_string()))
        }

        fn action(action_id: String, payload: String) -> Result<String, Error> {
            let lang = Lang::from_tag(&sbm::app::host::locale());
            let args: Value = serde_json::from_str(&payload).unwrap_or_else(|_| json!({}));
            let res = match action_id.as_str() {
                "load" => {
                    let (probe, loaded) = load_supported()?;
                    match loaded {
                        Some((manager, listing)) => {
                            build_listing_patch(&probe, manager, &listing, lang)
                        }
                        None => {
                            let desc = probe.description();
                            let msg = if desc.is_empty() {
                                pick_zh_tw(
                                    lang,
                                    "No supported service manager (systemd, Procd, or OpenRC) was detected on this host.",
                                    "此主机未检测到受支持的服务管理器（systemd、Procd 或 OpenRC）。",
                                    "此主機未偵測到支援的服務管理程式（systemd、Procd 或 OpenRC）。",
                                )
                                .to_string()
                            } else {
                                match lang {
                                    Lang::Zh => format!("检测到 `{desc}`。受支持的管理器：systemd、Procd、OpenRC。"),
                                    Lang::ZhTw => format!("偵測到 `{desc}`。支援的管理程式：systemd、Procd、OpenRC。"),
                                    _ => format!("Detected `{desc}`. Supported managers: systemd, Procd, OpenRC."),
                                }
                            };
                            let label = if probe.detected_name.is_empty() {
                                pick_zh_tw(lang, "Unsupported", "不支持", "不支援")
                            } else {
                                probe.detected_name.as_str()
                            };
                            UiActionResult::new()
                                .set("managerLabel", label)
                                .set("summaryText", "")
                                .set("unsupportedText", msg)
                                .set("noticeTitle", "")
                                .set("noticeDetail", "")
                                .set("hasUserScope", false)
                                .set("units", json!([]))
                        }
                    }
                }
                "inspect_unit" => {
                    let key = arg_key(&args);
                    let (probe, loaded) = load_supported()?;
                    let Some((manager, listing)) = loaded else {
                        return Err(Error::FailedPrecondition("unsupported service manager".into()));
                    };
                    let unit = require_unit(manager, &listing, key)?.clone();
                    let (log, log_err) = fetch_recent_log(manager, &unit)?;
                    let res = build_listing_patch(&probe, manager, &listing, lang);
                    apply_detail_patch(
                        res,
                        manager,
                        &unit,
                        listing.sampled_at_for(unit.scope),
                        log.as_ref(),
                        log_err.as_deref(),
                        lang,
                    )
                    .push_page("service_detail")
                }
                "unit_action" => {
                    let key = arg_key(&args);
                    let op_raw = args["op"].as_str().unwrap_or_default();
                    let op = ServiceAction::parse(op_raw).ok_or_else(|| {
                        Error::InvalidArgument(format!("unknown service action: {op_raw}"))
                    })?;
                    let from_detail = args["fromDetail"].as_bool().unwrap_or(false);

                    let (_, loaded) = load_supported()?;
                    let Some((manager, listing)) = loaded else {
                        return Err(Error::FailedPrecondition("unsupported service manager".into()));
                    };
                    let unit = require_unit(manager, &listing, key)?.clone();
                    let cmd = manager.command_for(&unit, op);
                    let out = if manager.needs_root(&unit) {
                        root::exec(&cmd)?
                    } else {
                        shell::exec(&cmd, None)?
                    };
                    if out.status != 0 {
                        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
                        let stdout = String::from_utf8_lossy(&out.stdout).trim().to_string();
                        let msg = if !stderr.is_empty() {
                            stderr
                        } else if !stdout.is_empty() {
                            stdout
                        } else {
                            format!("{} {} exited with {}", op.as_str(), unit.full_name, out.status)
                        };
                        return Err(Error::Internal(msg));
                    }

                    // Mutation succeeded: return immediately and schedule the refresh in a
                    // separate host request via `UiEffect::Trigger` so a slow refresh cannot
                    // cause the completed action to expire the host wall-clock deadline.
                    let ok_msg = format!("{} {}", action_past_label(op, lang), unit.full_name);
                    let mut res = UiActionResult::new()
                        .toast(UiTone::Success, truncate_utf8(&ok_msg, 512))
                        .trigger("load");
                    if from_detail {
                        res = res.pop_page();
                    }
                    res
                }
                "view_status" | "view_definition" => {
                    let key = arg_key(&args);
                    let is_def = action_id == "view_definition";
                    let (_, loaded) = load_supported()?;
                    let Some((manager, listing)) = loaded else {
                        return Err(Error::FailedPrecondition("unsupported service manager".into()));
                    };
                    let unit = require_unit(manager, &listing, key)?;
                    let cmd = if is_def {
                        manager.definition_command(unit)
                    } else {
                        manager.unit_status_command(unit)
                    };
                    let out = exec_cmd(&cmd)?;
                    if is_def && !out.succeeded() {
                        let msg = out.combined();
                        return Err(Error::Internal(if msg.is_empty() {
                            format!("reading unit file for {} exited with {}", unit.full_name, out.status)
                        } else {
                            msg
                        }));
                    }
                    // `systemctl status` and `rc-service status` legitimately exit non-zero for
                    // stopped/failed units; combine stdout + stderr verbatim.
                    let text = out.combined();
                    let lines = lines_from_output(
                        &text,
                        if is_def {
                            pick_zh_tw(lang, "(empty unit definition)", "（单元文件为空）", "（單元檔案為空）")
                        } else {
                            pick_zh_tw(lang, "(no status output)", "（无状态输出）", "（無狀態輸出）")
                        },
                    );
                    let sheet = if is_def { "unit_file" } else { "unit_status" };
                    UiActionResult::new()
                        .set("previewLines", json!(lines))
                        .open_sheet(sheet)
                }
                "stream_logs" => {
                    let key = arg_key(&args);
                    let (_, loaded) = load_supported()?;
                    let Some((manager, listing)) = loaded else {
                        return Err(Error::FailedPrecondition("unsupported service manager".into()));
                    };
                    let unit = require_unit(manager, &listing, key)?;
                    if !manager.supports_logs() {
                        return Err(Error::FailedPrecondition(format!(
                            "{} does not keep per-unit logs",
                            manager.display_name()
                        )));
                    }
                    let title = format!(
                        "{} · {}",
                        pick_zh_tw(lang, "Logs", "日志", "日誌"),
                        unit.full_name
                    );
                    UiActionResult::new().run_job(
                        "tailLogs",
                        Some(json!({ "unit": unit.key() })),
                        Some(truncate_utf8(&title, 180)),
                    )
                }
                other => return Err(Error::InvalidArgument(format!("unknown action: {other}"))),
            };
            res.to_json().map_err(|e| Error::Internal(e.to_string()))
        }

        fn card() -> Result<String, Error> {
            let lang = Lang::from_tag(&sbm::app::host::locale());
            let (_, loaded) = load_supported()?;
            let Some((_, listing)) = loaded else {
                return serde_json::to_string(&UiNode::hidden())
                    .map_err(|e| Error::Internal(e.to_string()));
            };
            let running = listing.units.iter().filter(|u| u.state == ServiceState::Running).count();
            let failed_units: Vec<&ServiceUnit> = listing
                .units
                .iter()
                .filter(|u| u.state == ServiceState::Failed)
                .collect();
            let mut children = vec![UiNode::row(
                10.0,
                vec![
                    UiNode::stat(pick_zh_tw(lang, "Running", "运行中", "執行中"))
                        .value(running.to_string())
                        .tone(UiTone::Success)
                        .build(),
                    UiNode::stat(pick_zh_tw(lang, "Failed", "失败", "失敗"))
                        .value(failed_units.len().to_string())
                        .tone(if failed_units.is_empty() {
                            UiTone::Neutral
                        } else {
                            UiTone::Danger
                        })
                        .build(),
                    UiNode::stat(pick_zh_tw(lang, "Total", "总计", "總計"))
                        .value(listing.units.len().to_string())
                        .tone(UiTone::Neutral)
                        .build(),
                ],
            )];
            if let Some(first_failed) = failed_units.first() {
                let mut banner =
                    UiNode::banner(pick_zh_tw(lang, "Failed unit", "失败单元", "失敗單元"))
                        .icon("error")
                        .title(first_failed.full_name.clone())
                        .monospace(true)
                        .tone(UiTone::Danger);
                if let Some(trailing) = problem_line_localized(first_failed, lang) {
                    banner = banner.trailing(trailing);
                }
                children.push(banner.build());
            }
            let node = UiNode::column(8.0, children);
            serde_json::to_string(&node).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    export!(ServicesPlugin);
}

#[cfg(test)]
mod tests {
    use super::*;
    use model::parse_probe;

    #[test]
    fn spec_stays_well_within_host_limits() {
        let spec = build_spec(Lang::En);
        assert!(spec.initial_state.len() <= 64, "too many initial_state keys: {}", spec.initial_state.len());
        assert!(spec.derived.len() <= 32, "too many derived nodes: {}", spec.derived.len());
        let encoded = spec.to_json().expect("serialize spec");
        let roundtrip: UiSpec = serde_json::from_str(&encoded).expect("deserialize spec");
        assert_eq!(roundtrip, spec);
        assert!(build_spec(Lang::Zh).to_json().unwrap().contains("需要关注"));
    }

    #[test]
    fn listing_patch_formats_counts_and_rows() {
        let probe = parse_probe("systemd\tDebian GNU/Linux 12");
        let mut sshd = ServiceUnit::new("sshd", ServiceUnitType::Service, ServiceScope::System, ServiceState::Running);
        sshd.set_enabled(Some(true));
        sshd.memory_bytes = Some(8 * 1024 * 1024);
        let mut broken = ServiceUnit::new("broken", ServiceUnitType::Service, ServiceScope::System, ServiceState::Failed);
        broken.set_enabled(Some(false));
        broken.result = Some("exit-code".into());
        broken.exit_status = Some(2);

        let listing = ServiceListing {
            units: vec![sshd, broken],
            notice: None,
            detail: None,
            sampled_at_millis: Some(1_770_000_000_000),
            system_sampled_at_millis: Some(1_770_000_000_000),
            user_sampled_at_millis: None,
        };
        let patch = build_listing_patch(&probe, ServiceManagerType::Systemd, &listing, Lang::En);
        assert_eq!(patch.patch["summaryText"], json!("1 running · 1 failed · 2 total"));
        let units = patch.patch["units"].as_array().unwrap();
        assert_eq!(units.len(), 2);
        assert_eq!(units[0]["disabledFilter"], json!(""));
        assert_eq!(units[1]["disabledFilter"], json!("disabled"));
        assert_eq!(units[1]["needsAttention"], json!("true"));

        let zh_patch = build_listing_patch(&probe, ServiceManagerType::Systemd, &listing, Lang::Zh);
        assert_eq!(zh_patch.patch["summaryText"], json!("1 运行中 · 1 失败 · 共 2"));
        assert_eq!(zh_patch.patch["units"][1]["stateBadge"], json!("失败"));
    }
}
