//! Standalone `serverbox.firewall` plugin for ServerBox App & Monitor.
//!
//! Zero host crate dependencies (`sbm_parser` is NOT imported) and zero `regex`
//! dependency: UFW and firewalld probing, parsing, validation, lockout reachability
//! analysis, change planning with keep-open rescue rules, and reactive UI live
//! entirely inside this `wasm32-wasip2` plugin.

pub mod model;

use model::change::{
    FirewallChange, FirewalldChange, Plan, PlanNote, UfwChange,
};
use model::firewalld::{
    self, FirewalldItem, FirewalldSnapshot, FirewalldTarget, FirewalldZone,
};
use model::ufw::{
    UfwAction, UfwChain, UfwDirection, UfwLog, UfwLogLevel, UfwPolicy, UfwRule,
    UfwRuleDraft, UfwSnapshot,
};
use model::{FirewallAccess, FirewallProbeResult, FirewallReach};
use sbm_plugin_sdk::{
    UiActionResult, UiActionSpec, UiDerived, UiDerivedOp, UiHeaderAction,
    UiItemMenuAction, UiNode, UiOption, UiSheetSpec, UiSpec, UiTone,
    i18n::{Lang, pick_zh_tw},
};
use serde_json::{Value, json};

const MAX_ITEMS_IN_UI: usize = 2000;

/// Truncates a string to at most `max_bytes` UTF-8 bytes with an ellipsis so
/// host validation caps (Toast <= 1024 B) are never exceeded.
pub use sbm_plugin_sdk::text::truncate_utf8_unicode_ellipsis as truncate_utf8;

pub fn build_spec(lang: Lang) -> UiSpec {
    let ufw_section = UiNode::column(
        10.0,
        vec![
            UiNode::row(
                8.0,
                vec![
                    UiNode::cond("isActive")
                        .truthy(true)
                        .then(vec![UiNode::button(
                            "ufw_disable",
                            pick_zh_tw(lang, "Disable", "禁用", "停用"),
                        )
                        .icon("stop")
                        .destructive(true)
                        .action(
                            UiActionSpec::remote("propose").with_arg("op", "ufw_disable"),
                        )
                        .build()])
                        .otherwise(vec![UiNode::button(
                            "ufw_enable",
                            pick_zh_tw(lang, "Enable", "启用", "啟用"),
                        )
                        .icon("play_arrow")
                        .primary(true)
                        .action(
                            UiActionSpec::remote("propose").with_arg("op", "ufw_enable"),
                        )
                        .build()])
                        .build(),
                    UiNode::button("ufw_reload", pick_zh_tw(lang, "Reload", "重载", "重載"))
                        .icon("refresh")
                        .action(
                            UiActionSpec::remote("propose").with_arg("op", "ufw_reload"),
                        )
                        .build(),
                    UiNode::button(
                        "ufw_settings_btn",
                        pick_zh_tw(lang, "Policies", "策略", "原則"),
                    )
                    .icon("tune")
                    .action(UiActionSpec::open_sheet("ufw_settings"))
                    .build(),
                    UiNode::button(
                        "ufw_add_btn",
                        pick_zh_tw(lang, "Add rule", "添加规则", "新增規則"),
                    )
                    .icon("add")
                    .action(UiActionSpec::open_sheet("ufw_add"))
                    .build(),
                ],
            ),
            UiNode::search_bar(
                "ufw_search",
                "query",
                pick_zh_tw(
                    lang,
                    "Filter rules by port, address, app, comment...",
                    "按端口、地址、应用或备注筛选规则...",
                    "依連接埠、位址、應用程式或備註篩選規則...",
                ),
            ),
            UiNode::chip_group(
                "ufw_filter",
                vec![
                    UiOption::new("all", pick_zh_tw(lang, "All", "全部", "全部")),
                    UiOption::new("allow", pick_zh_tw(lang, "Allow", "允许", "允許")),
                    UiOption::new("deny", pick_zh_tw(lang, "Deny", "拒绝", "拒絕")),
                    UiOption::new("reject", pick_zh_tw(lang, "Reject", "驳回", "駁回")),
                    UiOption::new("limit", pick_zh_tw(lang, "Limit", "限流", "限流")),
                ],
            )
            .selected(["all"])
            .bind("actionFilter")
            .build(),
            UiNode::section_header_bound(
                pick_zh_tw(lang, "Rules", "规则", "規則"),
                "filteredUfwCount",
            ),
            UiNode::item_list("ufw_rules_list", "filteredUfwRules", "key", "title")
                .subtitle_field("subtitle")
                .badge_field("actionBadge")
                .tag_field("tag")
                .meta_field("meta")
                .row_action(
                    UiActionSpec::open_sheet("rule_detail")
                        .with_from_row("detailTitle", "title")
                        .with_from_row("detailBody", "detail"),
                )
                .menu_actions(vec![
                    UiItemMenuAction::new(
                        pick_zh_tw(lang, "Details", "详情", "詳情"),
                        UiActionSpec::open_sheet("rule_detail")
                            .with_from_row("detailTitle", "title")
                            .with_from_row("detailBody", "detail"),
                    )
                    .icon("visibility"),
                    UiItemMenuAction::new(
                        pick_zh_tw(lang, "Delete", "删除", "刪除"),
                        UiActionSpec::remote("propose")
                            .with_arg("op", "ufw_delete")
                            .with_from_row("tuplesJson", "tuplesJson"),
                    )
                    .icon("delete")
                    .destructive(true),
                ])
                .empty_text(pick_zh_tw(
                    lang,
                    "No firewall rules",
                    "暂无防火墙规则",
                    "尚無防火牆規則",
                ))
                .empty_icon("shield")
                .build(),
        ],
    );

    let fwd_section = UiNode::column(
        10.0,
        vec![
            UiNode::cond("fwdPanic")
                .truthy(true)
                .then(vec![UiNode::banner(pick_zh_tw(
                    lang,
                    "PANIC MODE",
                    "紧急模式",
                    "緊急模式",
                ))
                .icon("warning")
                .title(pick_zh_tw(
                    lang,
                    "All packets are currently dropped",
                    "当前已丢弃所有数据包",
                    "目前已捨棄所有封包",
                ))
                .trailing(pick_zh_tw(lang, "Disable", "禁用", "停用"))
                .tone(UiTone::Danger)
                .action(
                    UiActionSpec::remote("propose").with_arg("op", "fwd_panic_off"),
                )
                .build()])
                .build(),
            UiNode::cond("fwdDrifted")
                .truthy(true)
                .then(vec![UiNode::banner(pick_zh_tw(
                    lang,
                    "UNSAVED RUNTIME CHANGES",
                    "运行时变更未保存",
                    "執行期變更未儲存",
                ))
                .icon("info")
                .title(pick_zh_tw(
                    lang,
                    "Runtime differs from permanent config",
                    "运行时配置与永久配置不一致",
                    "執行期設定與永久設定不一致",
                ))
                .trailing(pick_zh_tw(lang, "Save", "保存", "儲存"))
                .tone(UiTone::Warning)
                .action(
                    UiActionSpec::remote("propose").with_arg("op", "fwd_save_runtime"),
                )
                .build()])
                .build(),
            UiNode::banner(pick_zh_tw(lang, "ZONE", "区域", "區域"))
                .icon("layers")
                .title_key("fwdZoneBanner")
                .trailing(pick_zh_tw(lang, "Switch", "切换", "切換"))
                .tone(UiTone::Primary)
                .action(UiActionSpec::open_sheet("fwd_zones"))
                .build(),
            UiNode::row(
                8.0,
                vec![
                    UiNode::cond("isActive")
                        .truthy(true)
                        .then(vec![UiNode::button(
                            "fwd_stop",
                            pick_zh_tw(lang, "Stop", "停止", "停止"),
                        )
                        .icon("stop")
                        .destructive(true)
                        .action(
                            UiActionSpec::remote("propose").with_arg("op", "fwd_stop"),
                        )
                        .build()])
                        .otherwise(vec![UiNode::button(
                            "fwd_start",
                            pick_zh_tw(lang, "Start", "启动", "啟動"),
                        )
                        .icon("play_arrow")
                        .primary(true)
                        .action(
                            UiActionSpec::remote("propose").with_arg("op", "fwd_start"),
                        )
                        .build()])
                        .build(),
                    UiNode::cond("isActive")
                        .truthy(true)
                        .then(vec![UiNode::button(
                            "fwd_reload",
                            pick_zh_tw(lang, "Reload", "重载", "重載"),
                        )
                        .icon("refresh")
                        .action(
                            UiActionSpec::remote("propose").with_arg("op", "fwd_reload"),
                        )
                        .build()])
                        .build(),
                    UiNode::button(
                        "fwd_zone_settings_btn",
                        pick_zh_tw(lang, "Zone", "区域", "區域"),
                    )
                    .icon("tune")
                    .action(UiActionSpec::open_sheet("fwd_zone_settings"))
                    .build(),
                    UiNode::button("fwd_add_btn", pick_zh_tw(lang, "Add", "添加", "新增"))
                        .icon("add")
                        .action(UiActionSpec::open_sheet("fwd_add"))
                        .build(),
                ],
            ),
            UiNode::search_bar(
                "fwd_search",
                "query",
                pick_zh_tw(
                    lang,
                    "Filter zone entries...",
                    "筛选区域条目...",
                    "篩選區域項目...",
                ),
            ),
            UiNode::chip_group(
                "fwd_category",
                vec![
                    UiOption::new("all", pick_zh_tw(lang, "All", "全部", "全部")),
                    UiOption::new("service", pick_zh_tw(lang, "Services", "服务", "服務")),
                    UiOption::new("port", pick_zh_tw(lang, "Ports", "端口", "連接埠")),
                    UiOption::new("rich_rule", pick_zh_tw(lang, "Rich rules", "富规则", "進階規則")),
                    UiOption::new("source", pick_zh_tw(lang, "Sources", "来源", "來源")),
                    UiOption::new("interface", pick_zh_tw(lang, "Interfaces", "接口", "介面")),
                    UiOption::new("forward_port", pick_zh_tw(lang, "Forward", "转发", "轉發")),
                ],
            )
            .selected(["all"])
            .bind("fwdCategory")
            .build(),
            UiNode::section_header_bound(
                pick_zh_tw(lang, "Zone entries", "区域条目", "區域項目"),
                "filteredFwdCount",
            ),
            UiNode::item_list("fwd_entries_list", "filteredFwdEntries", "key", "title")
                .subtitle_field("subtitle")
                .badge_field("kindBadge")
                .tag_field("scopeTag")
                .meta_field("meta")
                .row_action(
                    UiActionSpec::open_sheet("rule_detail")
                        .with_from_row("detailTitle", "title")
                        .with_from_row("detailBody", "detail"),
                )
                .menu_actions(vec![
                    UiItemMenuAction::new(
                        pick_zh_tw(lang, "Details", "详情", "詳情"),
                        UiActionSpec::open_sheet("rule_detail")
                            .with_from_row("detailTitle", "title")
                            .with_from_row("detailBody", "detail"),
                    )
                    .icon("visibility"),
                    UiItemMenuAction::new(
                        pick_zh_tw(lang, "Remove", "移除", "移除"),
                        UiActionSpec::remote("propose")
                            .with_arg("op", "fwd_remove")
                            .with_from_row("zone", "zone")
                            .with_from_row("itemKind", "category")
                            .with_from_row("value", "rawValue"),
                    )
                    .icon("delete")
                    .destructive(true),
                ])
                .empty_text(pick_zh_tw(
                    lang,
                    "No entries in this zone",
                    "此区域暂无条目",
                    "此區域尚無項目",
                ))
                .empty_icon("shield")
                .build(),
        ],
    );

    let root = UiNode::column(
        10.0,
        vec![
            UiNode::row_between(
                8.0,
                vec![
                    UiNode::badge_bound("statusBadge")
                        .icon("shield")
                        .tone(UiTone::Neutral)
                        .build(),
                    UiNode::text_bound("summaryText").style("caption").build(),
                ],
            ),
            UiNode::cond("hasBoth")
                .truthy(true)
                .then(vec![UiNode::tabs(
                    "fw_kind_tabs",
                    vec![
                        UiOption::new("ufw", "ufw"),
                        UiOption::new("firewalld", "firewalld"),
                    ],
                )
                .selected("ufw")
                .bind("kind")
                .action(UiActionSpec::remote("switch_kind").with_send_keys(["kind"]))
                .build()])
                .build(),
            UiNode::cond("noticeTitle")
                .truthy(true)
                .then(vec![UiNode::banner(pick_zh_tw(lang, "NOTICE", "提示", "提示"))
                    .icon("warning")
                    .title_key("noticeTitle")
                    .trailing_key("noticeDetail")
                    .tone(UiTone::Warning)
                    .build()])
                .build(),
            UiNode::cond("accessBadge")
                .truthy(true)
                .then(vec![UiNode::kv_bound(
                    pick_zh_tw(lang, "Access", "权限", "權限"),
                    "accessBadge",
                    true,
                )])
                .build(),
            UiNode::cond("needsRoot")
                .truthy(true)
                .then(vec![UiNode::empty_builder(pick_zh_tw(
                    lang,
                    "Root required",
                    "需要 root 权限",
                    "需要 root 權限",
                ))
                .subtitle(pick_zh_tw(
                    lang,
                    "Root privileges are required to read firewall rules.",
                    "读取防火墙规则需要 root 权限。",
                    "讀取防火牆規則需要 root 權限。",
                ))
                .icon("lock")
                .action(
                    pick_zh_tw(lang, "Unlock", "解锁", "解鎖"),
                    UiActionSpec::remote("load").with_send_keys(["requestedKind", "fwdZone"]),
                )
                .build()])
                .otherwise(vec![UiNode::cond("canInstallFw")
                    .truthy(true)
                    .then(vec![UiNode::empty_builder(pick_zh_tw(
                        lang,
                        "Not installed",
                        "未安装",
                        "未安裝",
                    ))
                    .subtitle_key("unsupportedText")
                    .icon("shield")
                    .action(
                        pick_zh_tw(lang, "Install", "安装", "安裝"),
                        UiActionSpec::open_deps(["ufw", "firewalld"]),
                    )
                    .build()])
                    .otherwise(vec![UiNode::cond("unsupportedText")
                        .truthy(true)
                        .then(vec![UiNode::empty_builder(pick_zh_tw(
                            lang,
                            "Unavailable",
                            "不可用",
                            "無法使用",
                        ))
                        .subtitle_key("unsupportedText")
                        .icon("shield")
                        .build()])
                        .otherwise(vec![
                            UiNode::cond("kind")
                                .equals(json!("ufw"))
                                .then(vec![ufw_section])
                                .build(),
                            UiNode::cond("kind")
                                .equals(json!("firewalld"))
                                .then(vec![fwd_section])
                                .build(),
                        ])
                        .build()])
                    .build()])
                .build(),
        ],
    );

    let ufw_add_sheet = UiSheetSpec::new(
        pick_zh_tw(lang, "Add ufw rule", "添加 ufw 规则", "新增 ufw 規則"),
        UiNode::column(
            10.0,
            vec![
                UiNode::tabs(
                    "ufw_add_action",
                    vec![
                        UiOption::new("allow", pick_zh_tw(lang, "Allow", "允许", "允許")),
                        UiOption::new("deny", pick_zh_tw(lang, "Deny", "拒绝", "拒絕")),
                        UiOption::new("reject", pick_zh_tw(lang, "Reject", "驳回", "駁回")),
                        UiOption::new("limit", pick_zh_tw(lang, "Limit", "限流", "限流")),
                    ],
                )
                .selected("allow")
                .bind("ufwAddAction")
                .build(),
                UiNode::tabs(
                    "ufw_add_flow",
                    vec![
                        UiOption::new("incoming", pick_zh_tw(lang, "In", "入站", "入站")),
                        UiOption::new("outgoing", pick_zh_tw(lang, "Out", "出站", "出站")),
                        UiOption::new("routed", pick_zh_tw(lang, "Routed", "转发", "轉發")),
                    ],
                )
                .selected("incoming")
                .bind("ufwAddFlow")
                .build(),
                UiNode::select(
                    "ufw_add_proto",
                    vec![
                        UiOption::new("any", pick_zh_tw(lang, "Any", "任意", "任意")),
                        UiOption::new("tcp", "TCP"),
                        UiOption::new("udp", "UDP"),
                    ],
                )
                .label(pick_zh_tw(lang, "Protocol", "协议", "通訊協定"))
                .value("tcp")
                .bind("ufwAddProto")
                .build(),
                UiNode::input("ufw_add_port")
                    .label(pick_zh_tw(lang, "Destination port", "目标端口", "目的連接埠"))
                    .placeholder(pick_zh_tw(
                        lang,
                        "e.g. 443, 80,443, 6000:6010",
                        "例如 443, 80,443, 6000:6010",
                        "例如 443, 80,443, 6000:6010",
                    ))
                    .bind("ufwAddPort")
                    .build(),
                UiNode::input("ufw_add_app")
                    .label(pick_zh_tw(
                        lang,
                        "App profile (optional, overrides port)",
                        "应用配置（可选，覆盖端口）",
                        "應用程式設定檔（選填，覆寫連接埠）",
                    ))
                    .placeholder(pick_zh_tw(
                        lang,
                        "e.g. OpenSSH, Nginx Full",
                        "例如 OpenSSH, Nginx Full",
                        "例如 OpenSSH, Nginx Full",
                    ))
                    .bind("ufwAddApp")
                    .build(),
                UiNode::input("ufw_add_from")
                    .label(pick_zh_tw(
                        lang,
                        "From address / CIDR (optional)",
                        "来源地址 / CIDR（可选）",
                        "來源位址 / CIDR（選填）",
                    ))
                    .placeholder(pick_zh_tw(
                        lang,
                        "Any (e.g. 10.0.0.0/24)",
                        "任意（例如 10.0.0.0/24）",
                        "任意（例如 10.0.0.0/24）",
                    ))
                    .bind("ufwAddFrom")
                    .build(),
                UiNode::input("ufw_add_to")
                    .label(pick_zh_tw(
                        lang,
                        "To address / CIDR (optional)",
                        "目标地址 / CIDR（可选）",
                        "目的位址 / CIDR（選填）",
                    ))
                    .placeholder(pick_zh_tw(lang, "Any", "任意", "任意"))
                    .bind("ufwAddTo")
                    .build(),
                UiNode::input("ufw_add_iface_in")
                    .label(pick_zh_tw(
                        lang,
                        "Interface in (optional)",
                        "入站接口（可选）",
                        "入站介面（選填）",
                    ))
                    .placeholder(pick_zh_tw(
                        lang,
                        "e.g. eth0, tailscale0",
                        "例如 eth0, tailscale0",
                        "例如 eth0, tailscale0",
                    ))
                    .bind("ufwAddIfaceIn")
                    .build(),
                UiNode::input("ufw_add_iface_out")
                    .label(pick_zh_tw(
                        lang,
                        "Interface out (optional)",
                        "出站接口（可选）",
                        "出站介面（選填）",
                    ))
                    .placeholder(pick_zh_tw(lang, "e.g. eth0", "例如 eth0", "例如 eth0"))
                    .bind("ufwAddIfaceOut")
                    .build(),
                UiNode::select(
                    "ufw_add_log",
                    vec![
                        UiOption::new("none", pick_zh_tw(lang, "None", "无", "無")),
                        UiOption::new(
                            "log",
                            pick_zh_tw(lang, "New connections (log)", "新连接 (log)", "新連線 (log)"),
                        ),
                        UiOption::new(
                            "log-all",
                            pick_zh_tw(lang, "All packets (log-all)", "所有数据包 (log-all)", "所有封包 (log-all)"),
                        ),
                    ],
                )
                .label(pick_zh_tw(lang, "Rule logging", "规则日志", "規則記錄"))
                .value("none")
                .bind("ufwAddLog")
                .build(),
                UiNode::input("ufw_add_comment")
                    .label(pick_zh_tw(lang, "Comment (optional)", "备注（可选）", "備註（選填）"))
                    .placeholder(pick_zh_tw(lang, "Label for this rule", "此规则的说明", "此規則的說明"))
                    .bind("ufwAddComment")
                    .build(),
                UiNode::switch(
                    "ufw_add_prepend",
                    pick_zh_tw(lang, "Insert at top (prepend)", "插入顶部 (prepend)", "插入頂端 (prepend)"),
                )
                .subtitle(pick_zh_tw(
                    lang,
                    "Evaluated before existing rules",
                    "优先于现有规则匹配",
                    "優先於現有規則比對",
                ))
                .bind("ufwAddPrepend")
                .build(),
            ],
        ),
    )
    .submit(
        pick_zh_tw(lang, "Add rule", "添加规则", "新增規則"),
        UiActionSpec::remote("propose")
            .with_arg("op", "ufw_add")
            .with_arg("fromSheet", true)
            .with_send_keys([
                "ufwAddAction",
                "ufwAddFlow",
                "ufwAddProto",
                "ufwAddPort",
                "ufwAddApp",
                "ufwAddFrom",
                "ufwAddTo",
                "ufwAddIfaceIn",
                "ufwAddIfaceOut",
                "ufwAddLog",
                "ufwAddComment",
                "ufwAddPrepend",
            ]),
    );

    let ufw_settings_sheet = UiSheetSpec::new(
        pick_zh_tw(lang, "ufw policies & logging", "ufw 策略与日志", "ufw 原則與記錄"),
        UiNode::column(
            10.0,
            vec![
                UiNode::select(
                    "ufw_pol_in",
                    vec![
                        UiOption::new("allow", pick_zh_tw(lang, "Allow", "允许", "允許")),
                        UiOption::new("deny", pick_zh_tw(lang, "Deny", "拒绝", "拒絕")),
                        UiOption::new("reject", pick_zh_tw(lang, "Reject", "驳回", "駁回")),
                    ],
                )
                .label(pick_zh_tw(lang, "Incoming policy", "入站策略", "入站原則"))
                .value("deny")
                .bind("ufwIncoming")
                .action(
                    UiActionSpec::remote("propose")
                        .with_arg("op", "ufw_policy")
                        .with_arg("chain", "incoming")
                        .with_arg("fromSheet", true)
                        .with_send_keys(["ufwIncoming"]),
                )
                .build(),
                UiNode::select(
                    "ufw_pol_out",
                    vec![
                        UiOption::new("allow", pick_zh_tw(lang, "Allow", "允许", "允許")),
                        UiOption::new("deny", pick_zh_tw(lang, "Deny", "拒绝", "拒絕")),
                        UiOption::new("reject", pick_zh_tw(lang, "Reject", "驳回", "駁回")),
                    ],
                )
                .label(pick_zh_tw(lang, "Outgoing policy", "出站策略", "出站原則"))
                .value("allow")
                .bind("ufwOutgoing")
                .action(
                    UiActionSpec::remote("propose")
                        .with_arg("op", "ufw_policy")
                        .with_arg("chain", "outgoing")
                        .with_arg("fromSheet", true)
                        .with_send_keys(["ufwOutgoing"]),
                )
                .build(),
                UiNode::select(
                    "ufw_pol_routed",
                    vec![
                        UiOption::new("allow", pick_zh_tw(lang, "Allow", "允许", "允許")),
                        UiOption::new("deny", pick_zh_tw(lang, "Deny", "拒绝", "拒絕")),
                        UiOption::new("reject", pick_zh_tw(lang, "Reject", "驳回", "駁回")),
                    ],
                )
                .label(pick_zh_tw(lang, "Routed policy", "转发策略", "轉發原則"))
                .value("deny")
                .bind("ufwRouted")
                .action(
                    UiActionSpec::remote("propose")
                        .with_arg("op", "ufw_policy")
                        .with_arg("chain", "routed")
                        .with_arg("fromSheet", true)
                        .with_send_keys(["ufwRouted"]),
                )
                .build(),
                UiNode::select(
                    "ufw_logging",
                    vec![
                        UiOption::new("off", pick_zh_tw(lang, "Off", "关闭", "關閉")),
                        UiOption::new("low", pick_zh_tw(lang, "Low", "低", "低")),
                        UiOption::new("medium", pick_zh_tw(lang, "Medium", "中", "中")),
                        UiOption::new("high", pick_zh_tw(lang, "High", "高", "高")),
                        UiOption::new("full", pick_zh_tw(lang, "Full", "全部", "完整")),
                    ],
                )
                .label(pick_zh_tw(lang, "Logging level", "日志级别", "記錄等級"))
                .value("low")
                .bind("ufwLogging")
                .action(
                    UiActionSpec::remote("propose")
                        .with_arg("op", "ufw_logging")
                        .with_arg("keepSheet", true)
                        .with_send_keys(["ufwLogging"]),
                )
                .build(),
            ],
        ),
    );

    let fwd_zones_sheet = UiSheetSpec::new(
        pick_zh_tw(lang, "Select zone", "选择区域", "選擇區域"),
        UiNode::item_list("fwd_zones_list", "fwdZones", "name", "name")
            .subtitle_field("subtitle")
            .badge_field("badge")
            .tag_field("tag")
            .meta_field("meta")
            .row_action(
                UiActionSpec::remote("select_zone")
                    .with_from_row("zone", "name")
                    .with_from_row("banner", "banner")
                    .with_from_row("targetKey", "targetKey")
                    .with_from_row("masquerade", "masquerade")
                    .with_from_row("needsReload", "needsReload"),
            )
            .empty_text(pick_zh_tw(lang, "No zones", "无区域", "無區域"))
            .empty_icon("layers")
            .build(),
    );

    let fwd_zone_settings_sheet = UiSheetSpec::new(
        pick_zh_tw(lang, "Zone settings", "区域设置", "區域設定"),
        UiNode::column(
            10.0,
            vec![
                UiNode::kv_bound(pick_zh_tw(lang, "Zone", "区域", "區域"), "fwdZone", true),
                UiNode::kv_bound(
                    pick_zh_tw(lang, "Default zone", "默认区域", "預設區域"),
                    "fwdDefaultZone",
                    true,
                ),
                UiNode::button(
                    "fwd_set_default",
                    pick_zh_tw(lang, "Set as default zone", "设为默认区域", "設為預設區域"),
                )
                .icon("check_circle")
                .action(
                    UiActionSpec::remote("propose")
                        .with_arg("op", "fwd_default_zone")
                        .with_arg("fromSheet", true)
                        .with_send_keys(["fwdZone"]),
                )
                .build(),
                UiNode::select(
                    "fwd_target_select",
                    vec![
                        UiOption::new(
                            "default_target",
                            pick_zh_tw(lang, "default (reject)", "default（驳回）", "default（駁回）"),
                        ),
                        UiOption::new("accept", "ACCEPT"),
                        UiOption::new("drop", "DROP"),
                        UiOption::new("reject", "%%REJECT%%"),
                    ],
                )
                .label(pick_zh_tw(lang, "Zone target", "区域目标", "區域目標"))
                .value("default_target")
                .bind("fwdZoneTarget")
                .action(
                    UiActionSpec::remote("propose")
                        .with_arg("op", "fwd_target")
                        .with_arg("fromSheet", true)
                        .with_send_keys(["fwdZone", "fwdZoneTarget"]),
                )
                .build(),
                UiNode::switch(
                    "fwd_masquerade_switch",
                    pick_zh_tw(lang, "Masquerade (NAT)", "地址伪装 (NAT)", "位址偽裝 (NAT)"),
                )
                .bind("fwdZoneMasquerade")
                .action(
                    UiActionSpec::remote("propose")
                        .with_arg("op", "fwd_masquerade")
                        .with_arg("keepSheet", true)
                        .with_send_keys(["fwdZone", "fwdZoneMasquerade"]),
                )
                .build(),
            ],
        ),
    );

    let fwd_add_sheet = UiSheetSpec::new(
        pick_zh_tw(lang, "Add zone entry", "添加区域条目", "新增區域項目"),
        UiNode::column(
            10.0,
            vec![
                UiNode::kv_bound(pick_zh_tw(lang, "Zone", "区域", "區域"), "fwdZone", true),
                UiNode::select(
                    "fwd_add_kind",
                    vec![
                        UiOption::new(
                            "port",
                            pick_zh_tw(lang, "Port (e.g. 8080/tcp)", "端口（例如 8080/tcp）", "連接埠（例如 8080/tcp）"),
                        ),
                        UiOption::new(
                            "service",
                            pick_zh_tw(lang, "Service (e.g. http, ssh)", "服务（例如 http, ssh）", "服務（例如 http, ssh）"),
                        ),
                        UiOption::new(
                            "source",
                            pick_zh_tw(lang, "Source (CIDR, MAC, ipset:)", "来源（CIDR, MAC, ipset:）", "來源（CIDR, MAC, ipset:）"),
                        ),
                        UiOption::new(
                            "interface",
                            pick_zh_tw(lang, "Interface (e.g. eth0)", "接口（例如 eth0）", "介面（例如 eth0）"),
                        ),
                        UiOption::new("rich_rule", pick_zh_tw(lang, "Rich rule", "富规则", "進階規則")),
                        UiOption::new("forward_port", pick_zh_tw(lang, "Forward port", "转发端口", "轉發連接埠")),
                    ],
                )
                .label(pick_zh_tw(lang, "Entry type", "条目类型", "項目類型"))
                .value("port")
                .bind("fwdAddKind")
                .build(),
                UiNode::input("fwd_add_value")
                    .label(pick_zh_tw(lang, "Value", "值", "值"))
                    .placeholder(pick_zh_tw(
                        lang,
                        "e.g. 8080/tcp, http, 10.0.0.0/24, eth0",
                        "例如 8080/tcp, http, 10.0.0.0/24, eth0",
                        "例如 8080/tcp, http, 10.0.0.0/24, eth0",
                    ))
                    .bind("fwdAddValue")
                    .build(),
                UiNode::cond("fwdServicesHint")
                    .truthy(true)
                    .then(vec![UiNode::text_bound("fwdServicesHint")
                        .style("caption")
                        .monospace(true)
                        .build()])
                    .build(),
            ],
        ),
    )
    .submit(
        pick_zh_tw(lang, "Add", "添加", "新增"),
        UiActionSpec::remote("propose")
            .with_arg("op", "fwd_add")
            .with_arg("fromSheet", true)
            .with_send_keys(["fwdZone", "fwdAddKind", "fwdAddValue"]),
    );

    let confirm_plan_sheet = UiSheetSpec::new(
        pick_zh_tw(lang, "Confirm firewall change", "确认防火墙变更", "確認防火牆變更"),
        UiNode::column(
            10.0,
            vec![
                UiNode::text_bound("planTitle").style("title").build(),
                UiNode::cond("planWarningTitle")
                    .truthy(true)
                    .then(vec![
                        UiNode::banner(pick_zh_tw(lang, "LOCKOUT RISK", "断连风险", "斷線風險"))
                            .icon("warning")
                            .title_key("planWarningTitle")
                            .tone(UiTone::Danger)
                            .build(),
                        UiNode::text_bound("planWarningDetail")
                            .style("caption")
                            .monospace(true)
                            .tone(UiTone::Danger)
                            .build(),
                    ])
                    .build(),
                UiNode::cond("planNote")
                    .truthy(true)
                    .then(vec![UiNode::banner(pick_zh_tw(lang, "NOTE", "提示", "提示"))
                        .icon("info")
                        .title_key("planNote")
                        .tone(UiTone::Warning)
                        .build()])
                    .build(),
                UiNode::cond("planHasKeepOpen")
                    .truthy(true)
                    .then(vec![UiNode::switch(
                        "plan_keep_open",
                        pick_zh_tw(
                            lang,
                            "Add keep-open rule(s) first",
                            "先添加放行保留规则",
                            "先新增保留連線規則",
                        ),
                    )
                    .subtitle(pick_zh_tw(
                        lang,
                        "Prevents locking out your current SSH access",
                        "防止当前 SSH 连接被阻断",
                        "防止目前 SSH 連線被阻斷",
                    ))
                    .value(true)
                    .bind("planKeepOpen")
                    .build()])
                    .build(),
                UiNode::section_header(pick_zh_tw(lang, "Commands", "命令", "命令")),
                UiNode::cond("planKeepOpen")
                    .truthy(true)
                    .then(vec![UiNode::text_bound("planCommandsWithKeepOpen")
                        .style("body")
                        .monospace(true)
                        .build()])
                    .otherwise(vec![UiNode::text_bound("planCommandsWithoutKeepOpen")
                        .style("body")
                        .monospace(true)
                        .build()])
                    .build(),
            ],
        ),
    )
    .submit(
        pick_zh_tw(lang, "Apply", "应用", "套用"),
        UiActionSpec::remote("apply_plan").with_send_keys([
            "planChangeJson",
            "planFingerprint",
            "planKeepOpen",
            "fwdZone",
        ]),
    )
    .destructive(true);

    let rule_detail_sheet = UiSheetSpec::new(
        pick_zh_tw(lang, "Details", "详情", "詳情"),
        UiNode::column(
            8.0,
            vec![
                UiNode::text_bound("detailTitle")
                    .style("title")
                    .monospace(true)
                    .build(),
                UiNode::text_bound("detailBody")
                    .style("body")
                    .monospace(true)
                    .build(),
            ],
        ),
    );

    UiSpec::new(root)
        .state("kind", "")
        .state("requestedKind", "")
        .state("hasBoth", false)
        .state("statusBadge", pick_zh_tw(lang, "Loading...", "加载中...", "載入中..."))
        .state("summaryText", "")
        .state("accessBadge", "")
        .state("noticeTitle", "")
        .state("noticeDetail", "")
        .state("unsupportedText", "")
        .state("canInstallFw", false)
        .state("needsRoot", false)
        .state("isActive", false)
        .state("query", "")
        .state("actionFilter", "all")
        .state("ufwIncoming", "deny")
        .state("ufwOutgoing", "allow")
        .state("ufwRouted", "deny")
        .state("ufwLogging", "low")
        .state("ufwRules", json!([]))
        .state("ufwAddAction", "allow")
        .state("ufwAddFlow", "incoming")
        .state("ufwAddProto", "tcp")
        .state("ufwAddPort", "")
        .state("ufwAddApp", "")
        .state("ufwAddFrom", "")
        .state("ufwAddTo", "")
        .state("ufwAddIfaceIn", "")
        .state("ufwAddIfaceOut", "")
        .state("ufwAddLog", "none")
        .state("ufwAddComment", "")
        .state("ufwAddPrepend", false)
        .state("fwdPanic", false)
        .state("fwdDrifted", false)
        .state("fwdDefaultZone", "")
        .state("fwdZone", "")
        .state("fwdZoneBanner", "")
        .state("fwdZoneTarget", "default_target")
        .state("fwdZoneMasquerade", false)
        .state("fwdZones", json!([]))
        .state("fwdCategory", "all")
        .state("fwdEntries", json!([]))
        .state("fwdAddKind", "port")
        .state("fwdAddValue", "")
        .state("fwdServicesHint", "")
        .state("planTitle", "")
        .state("planWarningTitle", "")
        .state("planWarningDetail", "")
        .state("planNote", "")
        .state("planHasKeepOpen", false)
        .state("planKeepOpen", false)
        .state("planCommandsWithKeepOpen", "")
        .state("planCommandsWithoutKeepOpen", "")
        .state("planChangeJson", "")
        .state("planFingerprint", "")
        .state("detailTitle", "")
        .state("detailBody", "")
        .derived(
            UiDerived::new("filteredUfwRules", "ufwRules")
                .op(UiDerivedOp::filter_eq("action")
                    .with_value_key("actionFilter")
                    .with_ignore_values(["all"]))
                .op(UiDerivedOp::search(
                    "query",
                    ["title", "subtitle", "actionBadge", "tag", "meta"],
                )),
        )
        .derived(UiDerived::new("filteredUfwCount", "filteredUfwRules").op(UiDerivedOp::count()))
        .derived(
            UiDerived::new("filteredFwdEntries", "fwdEntries")
                .op(UiDerivedOp::filter_eq("zone").with_value_key("fwdZone"))
                .op(UiDerivedOp::filter_eq("category")
                    .with_value_key("fwdCategory")
                    .with_ignore_values(["all"]))
                .op(UiDerivedOp::search(
                    "query",
                    ["title", "subtitle", "kindBadge", "scopeTag"],
                )),
        )
        .derived(UiDerived::new("filteredFwdCount", "filteredFwdEntries").op(UiDerivedOp::count()))
        .sheet("ufw_add", ufw_add_sheet)
        .sheet("ufw_settings", ufw_settings_sheet)
        .sheet("fwd_zones", fwd_zones_sheet)
        .sheet("fwd_zone_settings", fwd_zone_settings_sheet)
        .sheet("fwd_add", fwd_add_sheet)
        .sheet("confirm_plan", confirm_plan_sheet)
        .sheet("rule_detail", rule_detail_sheet)
        .header_action(UiHeaderAction::new(
            "fw_header_add",
            pick_zh_tw(lang, "Add", "添加", "新增"),
            "add",
            UiActionSpec::remote("open_add").with_send_keys(["kind", "needsRoot"]),
        ))
        .init_action("load")
        .refresh_action("load")
}

fn format_ufw_rule_title(r: &UfwRule) -> String {
    let target = if let Some(app) = &r.to.app {
        app.clone()
    } else if let Some(port) = &r.to.port {
        match &r.protocol {
            Some(p) => format!("{port}/{p}"),
            None => port.clone(),
        }
    } else if let Some(proto) = &r.protocol {
        proto.clone()
    } else {
        "Any".into()
    };
    let flow = if r.routed {
        "ROUTE"
    } else {
        match r.direction {
            UfwDirection::Incoming => "IN",
            UfwDirection::Outgoing => "OUT",
        }
    };
    format!("{target} · {flow}")
}

fn format_ufw_rule_subtitle(r: &UfwRule) -> String {
    let mut parts = Vec::new();
    let from = match (&r.from.address, &r.from.port) {
        (Some(a), Some(p)) => format!("from {a}:{p}"),
        (Some(a), None) => format!("from {a}"),
        (None, Some(p)) => format!("from :{p}"),
        (None, None) => "from any".into(),
    };
    parts.push(from);
    if let Some(to) = &r.to.address {
        parts.push(format!("to {to}"));
    }
    if let Some(iface) = &r.interface_in {
        parts.push(format!("in on {iface}"));
    }
    if let Some(iface) = &r.interface_out {
        parts.push(format!("out on {iface}"));
    }
    if let Some(log) = r.log {
        parts.push(log.token().into());
    }
    if let Some(comment) = &r.comment {
        parts.push(format!("# {comment}"));
    }
    parts.join(" · ")
}

fn format_ufw_rule_detail(r: &UfwRule, lang: Lang) -> String {
    let mut lines = vec![
        format!("{}: {}", pick_zh_tw(lang, "Action", "动作", "動作"), r.action.name()),
        format!(
            "{}: {}",
            pick_zh_tw(lang, "Direction", "方向", "方向"),
            if r.routed { "routed" } else { r.direction.token() }
        ),
        format!("{}: {}", pick_zh_tw(lang, "IP version", "IP 版本", "IP 版本"), r.ip_version.badge()),
    ];
    if let Some(p) = &r.protocol {
        lines.push(format!("{}: {p}", pick_zh_tw(lang, "Protocol", "协议", "通訊協定")));
    }
    if let Some(a) = &r.to.app {
        lines.push(format!("{}: {a}", pick_zh_tw(lang, "App profile", "应用配置", "應用程式設定檔")));
    }
    if let Some(p) = &r.to.port {
        lines.push(format!("{}: {p}", pick_zh_tw(lang, "To port", "目标端口", "目的連接埠")));
    }
    if let Some(a) = &r.to.address {
        lines.push(format!("{}: {a}", pick_zh_tw(lang, "To address", "目标地址", "目的位址")));
    }
    if let Some(a) = &r.from.address {
        lines.push(format!("{}: {a}", pick_zh_tw(lang, "From address", "来源地址", "來源位址")));
    }
    if let Some(p) = &r.from.port {
        lines.push(format!("{}: {p}", pick_zh_tw(lang, "From port", "来源端口", "來源連接埠")));
    }
    if let Some(i) = &r.interface_in {
        lines.push(format!("{}: {i}", pick_zh_tw(lang, "Interface in", "入站接口", "入站介面")));
    }
    if let Some(i) = &r.interface_out {
        lines.push(format!("{}: {i}", pick_zh_tw(lang, "Interface out", "出站接口", "出站介面")));
    }
    if let Some(c) = &r.comment {
        lines.push(format!("{}: {c}", pick_zh_tw(lang, "Comment", "备注", "備註")));
    }
    if !r.tuples.is_empty() {
        lines.push(String::new());
        lines.push(pick_zh_tw(lang, "Tuples:", "规则元组:", "規則元組:").into());
        for t in &r.tuples {
            lines.push(t.clone());
        }
    }
    lines.join("\n")
}

fn format_access_summary(accesses: &[FirewallAccess], reaches: &[FirewallReach]) -> String {
    accesses
        .iter()
        .zip(reaches.iter())
        .map(|(a, r)| format!("{} · {}", a.label(), r.label()))
        .collect::<Vec<_>>()
        .join(" | ")
}

pub fn build_ufw_patch(
    probe: &FirewallProbeResult,
    snap: &UfwSnapshot,
    accesses: &[FirewallAccess],
    lang: Lang,
) -> UiActionResult {
    let active = snap.active == Some(true);
    let ver = snap
        .version
        .as_deref()
        .filter(|v| !v.is_empty())
        .map(|v| format!("ufw {v}"))
        .unwrap_or_else(|| "ufw".into());
    let state_word = match snap.active {
        Some(true) => pick_zh_tw(lang, "Active", "已启用", "已啟用"),
        Some(false) => pick_zh_tw(lang, "Inactive", "未启用", "未啟用"),
        None => pick_zh_tw(lang, "Unknown", "未知", "未知"),
    };
    let status_badge = format!("{ver} · {state_word}");
    let incoming = snap
        .policies
        .get(&UfwChain::Incoming)
        .copied()
        .unwrap_or(UfwPolicy::Deny);
    let outgoing = snap
        .policies
        .get(&UfwChain::Outgoing)
        .copied()
        .unwrap_or(UfwPolicy::Allow);
    let routed = snap
        .policies
        .get(&UfwChain::Routed)
        .copied()
        .unwrap_or(UfwPolicy::Deny);
    let logging = snap.log_level.unwrap_or(UfwLogLevel::Low);

    let summary = match lang {
        Lang::Zh => format!("{} 条规则 · 入站 {} / 出站 {}", snap.rules.len(), incoming.name(), outgoing.name()),
        Lang::ZhTw => format!("{} 條規則 · 入站 {} / 出站 {}", snap.rules.len(), incoming.name(), outgoing.name()),
        _ => format!("{} rules · in {} / out {}", snap.rules.len(), incoming.name(), outgoing.name()),
    };

    let reaches: Vec<FirewallReach> = accesses
        .iter()
        .map(|a| snap.reach(a, None, None, None))
        .collect();
    let access_badge = format_access_summary(accesses, &reaches);

    let (notice_title, notice_detail) = if probe.both_active() {
        (
            pick_zh_tw(
                lang,
                "Both ufw and firewalld are active",
                "ufw 与 firewalld 同时处于启用状态",
                "ufw 與 firewalld 同時處於啟用狀態",
            )
            .to_string(),
            pick_zh_tw(
                lang,
                "Two firewalls active at once can conflict.",
                "两个防火墙同时启用可能导致规则冲突。",
                "兩個防火牆同時啟用可能導致規則衝突。",
            )
            .to_string(),
        )
    } else if snap.active.is_none() {
        (
            snap.status_line.clone().unwrap_or_else(|| {
                pick_zh_tw(
                    lang,
                    "Unable to determine ufw status",
                    "无法确定 ufw 状态",
                    "無法確定 ufw 狀態",
                )
                .into()
            }),
            String::new(),
        )
    } else {
        (String::new(), String::new())
    };

    let rows: Vec<Value> = snap
        .rules
        .iter()
        .take(MAX_ITEMS_IN_UI)
        .enumerate()
        .map(|(idx, r)| {
            let tuples_json = serde_json::to_string(&r.tuples).unwrap_or_else(|_| "[]".into());
            json!({
                "key": format!("ufw:{idx}:{}", r.tuples.first().map(String::as_str).unwrap_or("")),
                "action": r.action.name(),
                "actionBadge": r.action.name().to_ascii_uppercase(),
                "title": format_ufw_rule_title(r),
                "subtitle": format_ufw_rule_subtitle(r),
                "tag": r.ip_version.badge(),
                "meta": r.comment.clone().unwrap_or_default(),
                "detail": format_ufw_rule_detail(r, lang),
                "tuplesJson": tuples_json,
            })
        })
        .collect();

    UiActionResult::new()
        .set("kind", "ufw")
        .set("hasBoth", probe.has_both())
        .set("statusBadge", status_badge)
        .set("summaryText", summary)
        .set("accessBadge", access_badge)
        .set("noticeTitle", notice_title)
        .set("noticeDetail", notice_detail)
        .set("unsupportedText", "")
        .set("canInstallFw", false)
        .set("needsRoot", false)
        .set("isActive", active)
        .set("ufwIncoming", incoming.name())
        .set("ufwOutgoing", outgoing.name())
        .set("ufwRouted", routed.name())
        .set("ufwLogging", logging.name())
        .set("ufwRules", Value::Array(rows))
}

fn zone_entries_for(
    zone_name: &str,
    rt: Option<&FirewalldZone>,
    perm: Option<&FirewalldZone>,
    services: &std::collections::HashMap<String, Vec<firewalld::FirewalldPort>>,
    lang: Lang,
) -> Vec<Value> {
    let mut out = Vec::new();

    let scope_tag = |in_rt: bool, in_perm: bool| -> &'static str {
        match (in_rt, in_perm) {
            (true, true) => "",
            (true, false) => pick_zh_tw(lang, "runtime only", "仅运行时", "僅執行期"),
            (false, true) => pick_zh_tw(lang, "permanent only", "仅永久", "僅永久"),
            (false, false) => "",
        }
    };

    let collect_union = |get: &dyn Fn(&FirewalldZone) -> Vec<String>| -> Vec<(String, bool, bool)> {
        let rt_list = rt.map(get).unwrap_or_default();
        let perm_list = perm.map(get).unwrap_or_default();
        let mut seen = Vec::new();
        for v in rt_list.iter().chain(perm_list.iter()) {
            if !seen.contains(v) {
                seen.push(v.clone());
            }
        }
        seen.into_iter()
            .map(|v| {
                let r = rt_list.contains(&v);
                let p = perm_list.contains(&v);
                (v, r, p)
            })
            .collect()
    };

    let mut push = |category: &str, badge: &str, title: String, subtitle: String, raw: String, in_rt: bool, in_perm: bool| {
        let tag = if rt.is_some() { scope_tag(in_rt, in_perm) } else { "" };
        let detail = match lang {
            Lang::Zh => format!("区域: {zone_name}\n类型: {badge}\n值: {raw}\n运行时: {in_rt}\n永久: {in_perm}"),
            Lang::ZhTw => format!("區域: {zone_name}\n類型: {badge}\n值: {raw}\n執行期: {in_rt}\n永久: {in_perm}"),
            _ => format!("Zone: {zone_name}\nType: {badge}\nValue: {raw}\nRuntime: {in_rt}\nPermanent: {in_perm}"),
        };
        out.push(json!({
            "key": format!("{zone_name}:{category}:{raw}"),
            "zone": zone_name,
            "category": category,
            "kindBadge": badge,
            "title": title,
            "subtitle": subtitle,
            "scopeTag": tag,
            "meta": "",
            "rawValue": raw,
            "detail": detail,
        }));
    };

    for (svc, in_rt, in_perm) in collect_union(&|z| z.services.clone()) {
        let ports_str = services
            .get(&svc)
            .map(|ps| {
                ps.iter()
                    .map(|p| p.to_string())
                    .collect::<Vec<_>>()
                    .join(", ")
            })
            .unwrap_or_default();
        push("service", "SERVICE", svc.clone(), ports_str, svc, in_rt, in_perm);
    }

    for (port, in_rt, in_perm) in collect_union(&|z| z.ports.iter().map(|p| p.to_string()).collect())
    {
        push(
            "port",
            "PORT",
            port.clone(),
            pick_zh_tw(lang, "Allowed port", "已放行端口", "已放行連接埠").into(),
            port,
            in_rt,
            in_perm,
        );
    }

    for (rule, in_rt, in_perm) in
        collect_union(&|z| z.rich_rules.iter().map(|r| r.raw.clone()).collect())
    {
        push(
            "rich_rule",
            "RICH",
            rule.clone(),
            pick_zh_tw(lang, "Rich rule", "富规则", "進階規則").into(),
            rule,
            in_rt,
            in_perm,
        );
    }

    for (src, in_rt, in_perm) in collect_union(&|z| z.sources.clone()) {
        push(
            "source",
            "SOURCE",
            src.clone(),
            pick_zh_tw(lang, "Source binding", "来源绑定", "來源繫結").into(),
            src,
            in_rt,
            in_perm,
        );
    }

    for (iface, in_rt, in_perm) in collect_union(&|z| z.interfaces.clone()) {
        push(
            "interface",
            "IFACE",
            iface.clone(),
            pick_zh_tw(lang, "Bound interface", "绑定接口", "繫結介面").into(),
            iface,
            in_rt,
            in_perm,
        );
    }

    for (fp, in_rt, in_perm) in collect_union(&|z| z.forward_ports.clone()) {
        push(
            "forward_port",
            "FORWARD",
            fp.clone(),
            pick_zh_tw(lang, "Port forwarding", "端口转发", "連接埠轉發").into(),
            fp,
            in_rt,
            in_perm,
        );
    }

    out
}

pub fn build_firewalld_patch(
    probe: &FirewallProbeResult,
    snap: &FirewalldSnapshot,
    accesses: &[FirewallAccess],
    preferred_zone: Option<&str>,
    lang: Lang,
) -> UiActionResult {
    let ver = snap
        .version
        .as_deref()
        .filter(|v| !v.is_empty())
        .map(|v| format!("firewalld {v}"))
        .unwrap_or_else(|| "firewalld".into());
    let state_word = if snap.running {
        pick_zh_tw(lang, "Running", "运行中", "執行中")
    } else {
        pick_zh_tw(lang, "Stopped", "已停止", "已停止")
    };
    let status_badge = format!("{ver} · {state_word}");
    let zones = snap.zones();
    let active_count = zones.iter().filter(|z| z.active).count();
    let summary = match lang {
        Lang::Zh => format!("{} 个区域 · {active_count} 个活跃", zones.len()),
        Lang::ZhTw => format!("{} 個區域 · {active_count} 個啟用中", zones.len()),
        _ => format!("{} zones · {active_count} active", zones.len()),
    };

    let reaches: Vec<FirewallReach> = accesses
        .iter()
        .map(|a| snap.reach(a, None, None, None, None))
        .collect();
    let access_badge = format_access_summary(accesses, &reaches);

    let access_zones: Vec<String> = accesses
        .iter()
        .filter_map(|a| match &snap.zones_for(a, None, None)[..] {
            [one] => Some(one.name.clone()),
            _ => None,
        })
        .collect();

    let selected_zone_name = preferred_zone
        .filter(|z| !z.is_empty() && snap.zone(z, false).is_some())
        .map(str::to_owned)
        .or_else(|| access_zones.first().cloned())
        .or_else(|| snap.default_zone.clone())
        .or_else(|| zones.first().map(|z| z.name.clone()))
        .unwrap_or_default();

    let selected_zone = snap.zone(&selected_zone_name, false);
    let zone_target = selected_zone
        .map(|z| z.target.key())
        .unwrap_or("default_target");
    let zone_masq = selected_zone.is_some_and(|z| z.masquerade);
    let zone_banner_for = |z: &FirewalldZone| -> String {
        let mut tags = Vec::new();
        if snap.default_zone.as_deref() == Some(z.name.as_str()) {
            tags.push(pick_zh_tw(lang, "default", "默认", "預設"));
        }
        if z.active {
            tags.push(pick_zh_tw(lang, "active", "活跃", "啟用中"));
        }
        if access_zones.contains(&z.name) {
            tags.push(pick_zh_tw(lang, "this connection", "当前连接", "目前連線"));
        }
        let target_label = pick_zh_tw(lang, "target", "目标", "目標");
        if tags.is_empty() {
            format!("{} · {target_label} {}", z.name, z.target.token())
        } else {
            format!("{} ({}) · {target_label} {}", z.name, tags.join(", "), z.target.token())
        }
    };

    let zone_banner = selected_zone
        .map(zone_banner_for)
        .unwrap_or_else(|| selected_zone_name.clone());

    // Put selected zone first so its entries are never crowded out by other zones.
    let mut all_zone_names: Vec<String> = Vec::new();
    if !selected_zone_name.is_empty() {
        all_zone_names.push(selected_zone_name.clone());
    }
    for z in zones {
        if !all_zone_names.contains(&z.name) {
            all_zone_names.push(z.name.clone());
        }
    }
    for pz in &snap.permanent {
        if !all_zone_names.contains(&pz.name) {
            all_zone_names.push(pz.name.clone());
        }
    }
    let mut entries = Vec::new();
    let mut loaded_zones = std::collections::HashSet::new();
    let mut selected_truncated = false;
    for zname in &all_zone_names {
        let rt = snap
            .runtime
            .as_deref()
            .and_then(|zs| zs.iter().find(|z| z.name == *zname));
        let perm = snap.permanent.iter().find(|z| z.name == *zname);
        let z_entries = zone_entries_for(zname, rt, perm, &snap.services, lang);
        if *zname == selected_zone_name {
            if z_entries.len() > MAX_ITEMS_IN_UI {
                selected_truncated = true;
            }
            entries.extend(z_entries.into_iter().take(MAX_ITEMS_IN_UI));
            loaded_zones.insert(zname.clone());
        } else if entries.len() + z_entries.len() <= MAX_ITEMS_IN_UI {
            entries.extend(z_entries);
            loaded_zones.insert(zname.clone());
        }
    }

    let zone_rows: Vec<Value> = zones
        .iter()
        .map(|z| {
            let is_default = snap.default_zone.as_deref() == Some(z.name.as_str());
            let is_conn = access_zones.contains(&z.name);
            let badge = if is_default {
                pick_zh_tw(lang, "DEFAULT", "默认", "預設")
            } else if z.active {
                pick_zh_tw(lang, "ACTIVE", "活跃", "啟用中")
            } else {
                ""
            };
            let tag = if is_conn {
                pick_zh_tw(lang, "this connection", "当前连接", "目前連線")
            } else {
                ""
            };
            let subtitle = match lang {
                Lang::Zh => format!(
                    "目标 {} · {} 服务 · {} 端口 · {} 规则",
                    z.target.token(),
                    z.services.len(),
                    z.ports.len(),
                    z.rich_rules.len()
                ),
                Lang::ZhTw => format!(
                    "目標 {} · {} 服務 · {} 連接埠 · {} 規則",
                    z.target.token(),
                    z.services.len(),
                    z.ports.len(),
                    z.rich_rules.len()
                ),
                _ => format!(
                    "target {} · {} services · {} ports · {} rules",
                    z.target.token(),
                    z.services.len(),
                    z.ports.len(),
                    z.rich_rules.len()
                ),
            };
            let meta = if z.interfaces.is_empty() {
                String::new()
            } else {
                z.interfaces.join(", ")
            };
            json!({
                "name": z.name,
                "subtitle": subtitle,
                "badge": badge,
                "tag": tag,
                "meta": meta,
                "banner": zone_banner_for(z),
                "targetKey": z.target.key(),
                "masquerade": z.masquerade,
                "needsReload": !loaded_zones.contains(&z.name),
            })
        })
        .collect();

    let services_hint = if snap.service_names.is_empty() {
        String::new()
    } else {
        let sample: Vec<&str> = snap
            .service_names
            .iter()
            .take(12)
            .map(String::as_str)
            .collect();
        let count = snap.service_names.len();
        let joined = sample.join(", ");
        let ell = if count > 12 { ", …" } else { "" };
        match lang {
            Lang::Zh => format!("已知服务 ({count}): {joined}{ell}"),
            Lang::ZhTw => format!("已知服務 ({count}): {joined}{ell}"),
            _ => format!("Known services ({count}): {joined}{ell}"),
        }
    };

    let (notice_title, notice_detail) = if probe.both_active() {
        (
            pick_zh_tw(
                lang,
                "Both ufw and firewalld are active",
                "ufw 与 firewalld 同时处于启用状态",
                "ufw 與 firewalld 同時處於啟用狀態",
            )
            .to_string(),
            pick_zh_tw(
                lang,
                "Two firewalls active at once can conflict.",
                "两个防火墙同时启用可能导致规则冲突。",
                "兩個防火牆同時啟用可能導致規則衝突。",
            )
            .to_string(),
        )
    } else if accesses.iter().any(|a| snap.shut_by_reload(a)) {
        (
            pick_zh_tw(
                lang,
                "Reload would block current access",
                "重载将阻断当前连接",
                "重載將阻斷目前連線",
            )
            .to_string(),
            pick_zh_tw(
                lang,
                "Save runtime to permanent before reloading.",
                "请先将运行时配置保存为永久配置再重载。",
                "請先將執行期設定儲存為永久設定再重載。",
            )
            .to_string(),
        )
    } else if selected_truncated {
        (
            match lang {
                Lang::Zh => format!("仅显示 {selected_zone_name} 的前 {MAX_ITEMS_IN_UI} 条"),
                Lang::ZhTw => format!("僅顯示 {selected_zone_name} 的前 {MAX_ITEMS_IN_UI} 條"),
                _ => format!("Showing first {MAX_ITEMS_IN_UI} entries in {selected_zone_name}"),
            },
            String::new(),
        )
    } else {
        (String::new(), String::new())
    };

    UiActionResult::new()
        .set("kind", "firewalld")
        .set("hasBoth", probe.has_both())
        .set("statusBadge", status_badge)
        .set("summaryText", summary)
        .set("accessBadge", access_badge)
        .set("noticeTitle", notice_title)
        .set("noticeDetail", notice_detail)
        .set("unsupportedText", "")
        .set("canInstallFw", false)
        .set("needsRoot", false)
        .set("isActive", snap.running)
        .set("fwdPanic", snap.panic)
        .set("fwdDrifted", snap.drifted())
        .set("fwdDefaultZone", snap.default_zone.clone().unwrap_or_default())
        .set("fwdZone", selected_zone_name)
        .set("fwdZoneBanner", zone_banner)
        .set("fwdZoneTarget", zone_target)
        .set("fwdZoneMasquerade", zone_masq)
        .set("fwdZones", Value::Array(zone_rows))
        .set("fwdEntries", Value::Array(entries))
        .set("fwdServicesHint", services_hint)
}

pub fn build_plan_sheet_patch(
    change: &FirewallChange,
    plan: &Plan,
    close_existing: bool,
    open_sheet: bool,
    lang: Lang,
) -> UiActionResult {
    let warnings: Vec<String> = plan
        .warnings()
        .map(|e| {
            let timing = if e.later {
                pick_zh_tw(lang, " (after reload)", "（重载后）", "（重載後）")
            } else {
                ""
            };
            format!(
                "{}: {} -> {}{timing}",
                e.access.label(),
                e.before.label(),
                e.after.label()
            )
        })
        .collect();
    let (warn_title, warn_detail) = if warnings.is_empty() {
        (String::new(), String::new())
    } else if plan.countdown {
        (
            pick_zh_tw(
                lang,
                "This change will block an active connection",
                "此变更将阻断当前活跃连接",
                "此變更將阻斷目前的作用中連線",
            )
            .to_string(),
            warnings.join("\n"),
        )
    } else {
        (
            pick_zh_tw(
                lang,
                "This change may restrict an active connection",
                "此变更可能限制当前活跃连接",
                "此變更可能限制目前的作用中連線",
            )
            .to_string(),
            warnings.join("\n"),
        )
    };
    let note = if plan.notes.contains(&PlanNote::ReloadLoses) {
        pick_zh_tw(
            lang,
            "Reload will discard unsaved runtime-only changes.",
            "重载将丢弃未保存的运行时变更。",
            "重載將捨棄未儲存的執行期變更。",
        )
        .to_string()
    } else {
        String::new()
    };
    let has_keep_open = !plan.keep_open.is_empty();
    let cmds_with_keep = plan.script_commands(true).join("\n");
    let cmds_without_keep = plan.script_commands(false).join("\n");
    let change_json = serde_json::to_string(change).unwrap_or_default();

    let mut res = UiActionResult::new()
        .set("planTitle", change.summary_title())
        .set("planWarningTitle", warn_title)
        .set("planWarningDetail", warn_detail)
        .set("planNote", note)
        .set("planHasKeepOpen", has_keep_open)
        .set("planKeepOpen", plan.keep_open_default)
        .set("planCommandsWithKeepOpen", cmds_with_keep)
        .set("planCommandsWithoutKeepOpen", cmds_without_keep)
        .set("planChangeJson", change_json)
        .set("planFingerprint", plan.fingerprint());
    if close_existing {
        res = res.close_sheet();
    }
    if open_sheet {
        res = res.open_sheet("confirm_plan");
    }
    res
}

pub fn parse_propose_change(payload: &Value) -> Result<FirewallChange, String> {
    let op = payload
        .get("op")
        .and_then(Value::as_str)
        .ok_or_else(|| "missing op".to_string())?;
    let str_field = |k: &str| payload.get(k).and_then(Value::as_str).unwrap_or("").trim().to_string();

    match op {
        "ufw_enable" => Ok(FirewallChange::Ufw(UfwChange::Enable)),
        "ufw_disable" => Ok(FirewallChange::Ufw(UfwChange::Disable)),
        "ufw_reload" => Ok(FirewallChange::Ufw(UfwChange::Reload)),
        "ufw_policy" => {
            let chain_s = str_field("chain");
            let chain = UfwChain::from_name(&chain_s)
                .ok_or_else(|| format!("invalid chain: {chain_s}"))?;
            let pol_key = match chain {
                UfwChain::Incoming => "ufwIncoming",
                UfwChain::Outgoing => "ufwOutgoing",
                UfwChain::Routed => "ufwRouted",
            };
            let pol_s = str_field(pol_key);
            let policy = UfwPolicy::from_name(&pol_s)
                .ok_or_else(|| format!("invalid policy: {pol_s}"))?;
            Ok(FirewallChange::Ufw(UfwChange::Policy { chain, policy }))
        }
        "ufw_logging" => {
            let lvl_s = str_field("ufwLogging");
            let level = UfwLogLevel::from_name(&lvl_s)
                .ok_or_else(|| format!("invalid log level: {lvl_s}"))?;
            Ok(FirewallChange::Ufw(UfwChange::Logging { level }))
        }
        "ufw_delete" => {
            let tuples_json = str_field("tuplesJson");
            let tuples: Vec<String> = serde_json::from_str(&tuples_json)
                .map_err(|_| "invalid rule tuple payload".to_string())?;
            if tuples.is_empty() {
                return Err("missing rule tuples".into());
            }
            Ok(FirewallChange::Ufw(UfwChange::DeleteRule { tuples }))
        }
        "ufw_add" => {
            let action = UfwAction::from_name(&str_field("ufwAddAction")).unwrap_or(UfwAction::Allow);
            let flow = str_field("ufwAddFlow");
            let (routed, direction) = match flow.as_str() {
                "outgoing" => (false, UfwDirection::Outgoing),
                "routed" => (true, UfwDirection::Incoming),
                _ => (false, UfwDirection::Incoming),
            };
            let proto_s = str_field("ufwAddProto");
            let protocol = if proto_s.is_empty() || proto_s == "any" {
                None
            } else {
                Some(proto_s)
            };
            let app_s = str_field("ufwAddApp");
            let app = if app_s.is_empty() { None } else { Some(app_s) };
            let log_s = str_field("ufwAddLog");
            let log = if log_s.is_empty() || log_s == "none" {
                None
            } else {
                UfwLog::from_token(&log_s)
            };
            let draft = UfwRuleDraft {
                action,
                direction,
                routed,
                protocol,
                port: str_field("ufwAddPort"),
                source_port: String::new(),
                app,
                from: str_field("ufwAddFrom"),
                to: str_field("ufwAddTo"),
                interface_in: str_field("ufwAddIfaceIn"),
                interface_out: str_field("ufwAddIfaceOut"),
                log,
                comment: str_field("ufwAddComment"),
                prepend: payload
                    .get("ufwAddPrepend")
                    .and_then(Value::as_bool)
                    .unwrap_or(false),
            };
            Ok(FirewallChange::Ufw(UfwChange::AddRule { draft }))
        }
        "fwd_start" => Ok(FirewallChange::Firewalld(FirewalldChange::Start)),
        "fwd_stop" => Ok(FirewallChange::Firewalld(FirewalldChange::Stop)),
        "fwd_reload" => Ok(FirewallChange::Firewalld(FirewalldChange::Reload)),
        "fwd_save_runtime" => Ok(FirewallChange::Firewalld(
            FirewalldChange::RuntimeToPermanent,
        )),
        "fwd_panic_off" => Ok(FirewallChange::Firewalld(FirewalldChange::PanicOff)),
        "fwd_default_zone" => {
            let zone = str_field("fwdZone");
            if zone.is_empty() {
                return Err("no zone selected".into());
            }
            Ok(FirewallChange::Firewalld(FirewalldChange::DefaultZone {
                zone,
            }))
        }
        "fwd_target" => {
            let zone = str_field("fwdZone");
            let target_s = str_field("fwdZoneTarget");
            let target = FirewalldTarget::from_key(&target_s)
                .ok_or_else(|| format!("invalid target: {target_s}"))?;
            Ok(FirewallChange::Firewalld(FirewalldChange::Target {
                zone,
                target,
            }))
        }
        "fwd_masquerade" => {
            let zone = str_field("fwdZone");
            let enabled = payload
                .get("fwdZoneMasquerade")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            Ok(FirewallChange::Firewalld(FirewalldChange::Masquerade {
                zone,
                enabled,
            }))
        }
        "fwd_add" => {
            let zone = str_field("fwdZone");
            let kind_s = str_field("fwdAddKind");
            let value = str_field("fwdAddValue");
            if zone.is_empty() {
                return Err("no zone selected".into());
            }
            if kind_s == "interface" {
                return Ok(FirewallChange::Firewalld(FirewalldChange::ChangeInterface {
                    zone,
                    iface: value,
                }));
            }
            let item = FirewalldItem::from_str_opt(&kind_s)
                .ok_or_else(|| format!("invalid entry type: {kind_s}"))?;
            Ok(FirewallChange::Firewalld(FirewalldChange::Add {
                zone,
                item,
                value,
            }))
        }
        "fwd_remove" => {
            let zone = str_field("zone");
            let kind_s = str_field("itemKind");
            let value = str_field("value");
            if zone.is_empty() {
                return Err("missing zone".into());
            }
            if kind_s == "interface" {
                return Ok(FirewallChange::Firewalld(FirewalldChange::RemoveInterface {
                    zone,
                    iface: value,
                }));
            }
            let item = FirewalldItem::from_str_opt(&kind_s)
                .ok_or_else(|| format!("invalid entry type: {kind_s}"))?;
            Ok(FirewallChange::Firewalld(FirewalldChange::Remove {
                zone,
                item,
                value,
            }))
        }
        other => Err(format!("unknown operation: {other}")),
    }
}

#[cfg(target_arch = "wasm32")]
mod guest {
    use super::*;
    use model::change::{ChangeError, firewalld_plan, ufw_plan};
    use model::ufw;
    use model::{FirewallKind, PROBE_SCRIPT, parse_probe, script};

    wit_bindgen::generate!({
        world: "serverbox:firewall/firewall@0.1.0",
        path: ["../../crates/sbm_app_runtime/wit", "wit"],
        generate_all,
    });

    use exports::serverbox::firewall::api::Guest as ApiGuest;
    use exports::sbm::app::ui::Guest as UiGuest;
    use sbm::app::{root, shell};
    use sbm::app::types::Error;

    struct FirewallPlugin;

    struct CmdOut {
        stdout: String,
        stderr: String,
        status: i32,
    }

    impl CmdOut {
        fn ok(&self) -> bool {
            self.status == 0
        }

        fn combined(&self) -> String {
            let err = self.stderr.trim();
            if !err.is_empty() {
                return err.to_owned();
            }
            self.stdout.trim().to_owned()
        }
    }

    fn exec_self(cmd: &str) -> Result<CmdOut, Error> {
        let out = shell::exec(cmd, None)?;
        Ok(CmdOut {
            stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
            stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
            status: out.status,
        })
    }

    fn exec_privileged(cmd: &str, already_root: bool) -> Result<CmdOut, Error> {
        let out = if already_root {
            shell::exec(cmd, None)?
        } else {
            root::exec(cmd)?
        };
        Ok(CmdOut {
            stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
            stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
            status: out.status,
        })
    }

    fn probe_firewall() -> Result<FirewallProbeResult, Error> {
        let out = exec_self(PROBE_SCRIPT)?;
        if !out.ok() && out.stdout.trim().is_empty() {
            let msg = out.combined();
            return Err(Error::Internal(if msg.is_empty() {
                format!("firewall probe exited with {}", out.status)
            } else {
                msg
            }));
        }
        Ok(parse_probe(&out.stdout))
    }

    enum LoadedSnapshot {
        Ufw(UfwSnapshot),
        Firewalld(FirewalldSnapshot),
    }

    fn read_snapshot(
        probe: &FirewallProbeResult,
        requested: Option<FirewallKind>,
    ) -> Result<(FirewallKind, LoadedSnapshot), Error> {
        let chosen = match requested {
            Some(FirewallKind::Ufw) if probe.has_ufw() => FirewallKind::Ufw,
            Some(FirewallKind::Firewalld) if probe.firewalld.is_some() => FirewallKind::Firewalld,
            _ => probe
                .preferred()
                .ok_or_else(|| Error::FailedPrecondition("no supported firewall installed".into()))?,
        };
        let cmd = match chosen {
            FirewallKind::Ufw => ufw::read_script(),
            FirewallKind::Firewalld => firewalld::read_script(),
        };
        let out = exec_privileged(&cmd, probe.root)?;
        if !out.ok() {
            let msg = out.combined();
            return Err(Error::Internal(if msg.is_empty() {
                format!("failed to read {} (exit {})", chosen.as_str(), out.status)
            } else {
                msg
            }));
        }
        let parsed = match chosen {
            FirewallKind::Ufw => ufw::parse(&out.stdout)
                .map(LoadedSnapshot::Ufw)
                .map_err(Error::Internal)?,
            FirewallKind::Firewalld => firewalld::parse(&out.stdout)
                .map(LoadedSnapshot::Firewalld)
                .map_err(Error::Internal)?,
        };
        Ok((chosen, parsed))
    }

    fn make_plan(
        probe: &FirewallProbeResult,
        change: &FirewallChange,
    ) -> Result<Plan, Result<ChangeError, Error>> {
        let accesses = probe.accesses();
        match change {
            FirewallChange::Ufw(c) => {
                let (_, snap) = read_snapshot(probe, Some(FirewallKind::Ufw)).map_err(Err)?;
                let LoadedSnapshot::Ufw(s) = snap else {
                    return Err(Err(Error::Internal("expected ufw snapshot".into())));
                };
                ufw_plan(&s, c, &accesses).map_err(Ok)
            }
            FirewallChange::Firewalld(c) => {
                let (_, snap) =
                    read_snapshot(probe, Some(FirewallKind::Firewalld)).map_err(Err)?;
                let LoadedSnapshot::Firewalld(s) = snap else {
                    return Err(Err(Error::Internal("expected firewalld snapshot".into())));
                };
                firewalld_plan(&s, c, &accesses).map_err(Ok)
            }
        }
    }

    fn target_zone_of(change: &FirewallChange, fallback: Option<&str>) -> Option<String> {
        match change {
            FirewallChange::Firewalld(
                FirewalldChange::DefaultZone { zone }
                | FirewalldChange::Target { zone, .. }
                | FirewalldChange::Masquerade { zone, .. }
                | FirewalldChange::Add { zone, .. }
                | FirewalldChange::Remove { zone, .. }
                | FirewalldChange::ChangeInterface { zone, .. }
                | FirewalldChange::RemoveInterface { zone, .. },
            ) => Some(zone.clone()),
            _ => fallback.filter(|z| !z.is_empty()).map(str::to_owned),
        }
    }

    fn reload_inline(
        fallback_probe: &FirewallProbeResult,
        kind: FirewallKind,
        preferred_zone: Option<&str>,
        lang: Lang,
    ) -> Option<UiActionResult> {
        let probe = probe_firewall().unwrap_or_else(|_| fallback_probe.clone());
        let accesses = probe.accesses();
        let (_, snap) = read_snapshot(&probe, Some(kind)).ok()?;
        Some(match snap {
            LoadedSnapshot::Ufw(s) => build_ufw_patch(&probe, &s, &accesses, lang),
            LoadedSnapshot::Firewalld(s) => {
                build_firewalld_patch(&probe, &s, &accesses, preferred_zone, lang)
            }
        })
    }

    fn execute_plan(
        probe: &FirewallProbeResult,
        change: &FirewallChange,
        plan: &Plan,
        keep_open: bool,
        close_sheet: bool,
        preferred_zone: Option<&str>,
        lang: Lang,
    ) -> Result<UiActionResult, Error> {
        let kind = match change {
            FirewallChange::Ufw(_) => FirewallKind::Ufw,
            FirewallChange::Firewalld(_) => FirewallKind::Firewalld,
        };
        let reload_zone = target_zone_of(change, preferred_zone);
        let cmd = script(&plan.script_commands(keep_open));
        let out = exec_privileged(&cmd, probe.root)?;
        if !out.ok() {
            let msg = out.combined();
            // Even when a multi-step script fails partway (e.g. firewalld runtime succeeded
            // before --permanent failed), refresh state so the UI reflects live kernel state.
            let mut res = reload_inline(probe, kind, reload_zone.as_deref(), lang)
                .unwrap_or_default();
            res = res.toast(
                UiTone::Danger,
                truncate_utf8(
                    &if msg.is_empty() {
                        match lang {
                            Lang::Zh => format!("命令退出，状态码 {}", out.status),
                            Lang::ZhTw => format!("命令退出，狀態碼 {}", out.status),
                            _ => format!("Command exited with {}", out.status),
                        }
                    } else {
                        msg
                    },
                    800,
                ),
            );
            return Ok(res);
        }
        // Reload inline within the same request so Monitor never prompts for sudo twice
        // and the selected firewalld zone is preserved seamlessly.
        let mut res = match reload_inline(probe, kind, reload_zone.as_deref(), lang) {
            Some(r) => r,
            None => {
                let reload_action = match kind {
                    FirewallKind::Ufw => "load_ufw",
                    FirewallKind::Firewalld => "load_firewalld",
                };
                UiActionResult::new().trigger(reload_action)
            }
        };
        if close_sheet {
            res = res.close_sheet();
        }
        res = res.toast(
            UiTone::Success,
            truncate_utf8(
                &match lang {
                    Lang::Zh => format!("已应用: {}", change.summary_title()),
                    Lang::ZhTw => format!("已套用: {}", change.summary_title()),
                    _ => format!("Applied: {}", change.summary_title()),
                },
                240,
            ),
        );
        // Reset add-form inputs after a successful add.
        if matches!(change, FirewallChange::Ufw(UfwChange::AddRule { .. })) {
            res = res
                .set("ufwAddPort", "")
                .set("ufwAddApp", "")
                .set("ufwAddFrom", "")
                .set("ufwAddTo", "")
                .set("ufwAddIfaceIn", "")
                .set("ufwAddIfaceOut", "")
                .set("ufwAddComment", "")
                .set("ufwAddPrepend", false);
        } else if matches!(
            change,
            FirewallChange::Firewalld(
                FirewalldChange::Add { .. } | FirewalldChange::ChangeInterface { .. }
            )
        ) {
            res = res.set("fwdAddValue", "");
        }
        Ok(res)
    }

    fn handle_load(payload: &Value, lang: Lang) -> Result<UiActionResult, Error> {
        let probe = probe_firewall()?;
        if !probe.is_linux() {
            return Ok(UiActionResult::new()
                .set("kind", "")
                .set("requestedKind", "")
                .set("hasBoth", false)
                .set("statusBadge", pick_zh_tw(lang, "Unsupported", "不支持", "不支援"))
                .set("summaryText", "")
                .set("accessBadge", "")
                .set("noticeTitle", "")
                .set("noticeDetail", "")
                .set("needsRoot", false)
                .set("canInstallFw", false)
                .set(
                    "unsupportedText",
                    pick_zh_tw(
                        lang,
                        "Firewall management is supported on Linux only.",
                        "防火墙管理仅支持 Linux。",
                        "防火牆管理僅支援 Linux。",
                    ),
                ));
        }
        let Some(preferred) = probe.preferred() else {
            return Ok(UiActionResult::new()
                .set("kind", "")
                .set("requestedKind", "")
                .set("hasBoth", false)
                .set("statusBadge", pick_zh_tw(lang, "Not installed", "未安装", "未安裝"))
                .set("summaryText", "")
                .set("accessBadge", "")
                .set("noticeTitle", "")
                .set("noticeDetail", "")
                .set("needsRoot", false)
                .set("canInstallFw", true)
                .set(
                    "unsupportedText",
                    pick_zh_tw(
                        lang,
                        "Neither ufw nor firewalld is installed on this server.",
                        "此服务器未安装 ufw 或 firewalld。",
                        "此伺服器未安裝 ufw 或 firewalld。",
                    ),
                ));
        };
        let requested = payload
            .get("kind")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .or_else(|| {
                payload
                    .get("requestedKind")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
            })
            .and_then(FirewallKind::from_str_opt);
        let chosen = match requested {
            Some(FirewallKind::Ufw) if probe.has_ufw() => FirewallKind::Ufw,
            Some(FirewallKind::Firewalld) if probe.firewalld.is_some() => FirewallKind::Firewalld,
            _ => preferred,
        };
        let preferred_zone = payload.get("fwdZone").and_then(Value::as_str);
        let accesses = probe.accesses();
        let snap = match read_snapshot(&probe, Some(chosen)) {
            Ok((_, snap)) => snap,
            // Monitor's NativeAppView relies on HTTP 403 PermissionDenied("sudo"|"root")
            // to open AppSudoDialog and retry; never swallow that sentinel!
            Err(Error::PermissionDenied(m)) if sbm_plugin_sdk::is_monitor_sudo_denied(&m) => {
                return Err(Error::PermissionDenied(m));
            }
            Err(Error::PermissionDenied(_)) => {
                let state_word = match (chosen, probe.ufw, probe.firewalld) {
                    (FirewallKind::Ufw, Some(true), _) => pick_zh_tw(lang, "Active", "已启用", "已啟用"),
                    (FirewallKind::Ufw, Some(false), _) => pick_zh_tw(lang, "Inactive", "未启用", "未啟用"),
                    (FirewallKind::Ufw, None, _) => pick_zh_tw(lang, "Unknown", "未知", "未知"),
                    (FirewallKind::Firewalld, _, Some(true)) => pick_zh_tw(lang, "Running", "运行中", "執行中"),
                    (FirewallKind::Firewalld, _, _) => pick_zh_tw(lang, "Stopped", "已停止", "已停止"),
                };
                return Ok(UiActionResult::new()
                    .set("kind", "")
                    .set("requestedKind", chosen.as_str())
                    .set("hasBoth", false)
                    .set("statusBadge", format!("{} · {state_word}", chosen.as_str()))
                    .set("summaryText", "")
                    .set("accessBadge", "")
                    .set("noticeTitle", "")
                    .set("noticeDetail", "")
                    .set("unsupportedText", "")
                    .set("canInstallFw", false)
                    .set("needsRoot", true));
            }
            Err(err) => return Err(err),
        };
        match snap {
            LoadedSnapshot::Ufw(s) => Ok(build_ufw_patch(&probe, &s, &accesses, lang)),
            LoadedSnapshot::Firewalld(s) => {
                Ok(build_firewalld_patch(&probe, &s, &accesses, preferred_zone, lang))
            }
        }
    }

    fn handle_propose(payload: &Value, lang: Lang) -> Result<UiActionResult, Error> {
        let from_sheet = payload
            .get("fromSheet")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let keep_sheet = payload
            .get("keepSheet")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let preferred_zone = payload.get("fwdZone").and_then(Value::as_str);
        let change = match parse_propose_change(payload) {
            Ok(c) => c,
            Err(msg) => {
                return Ok(UiActionResult::new().toast(UiTone::Warning, truncate_utf8(&msg, 400)));
            }
        };
        let probe = probe_firewall()?;
        let plan = match make_plan(&probe, &change) {
            Ok(p) => p,
            Err(Ok(ce)) => {
                return Ok(UiActionResult::new().toast(UiTone::Warning, ce.message()));
            }
            Err(Err(err)) => return Err(err),
        };
        if !plan.confirm {
            return execute_plan(
                &probe,
                &change,
                &plan,
                false,
                from_sheet && !keep_sheet,
                preferred_zone,
                lang,
            );
        }
        Ok(build_plan_sheet_patch(&change, &plan, from_sheet, true, lang))
    }

    fn handle_apply_plan(payload: &Value, lang: Lang) -> Result<UiActionResult, Error> {
        let change_json = payload
            .get("planChangeJson")
            .and_then(Value::as_str)
            .unwrap_or("");
        let expected_fp = payload
            .get("planFingerprint")
            .and_then(Value::as_str)
            .unwrap_or("");
        let keep_open = payload
            .get("planKeepOpen")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let preferred_zone = payload.get("fwdZone").and_then(Value::as_str);
        let change: FirewallChange = serde_json::from_str(change_json)
            .map_err(|e| Error::InvalidArgument(format!("invalid plan payload: {e}")))?;

        let probe = probe_firewall()?;
        let fresh = match make_plan(&probe, &change) {
            Ok(p) => p,
            Err(Ok(ce)) => {
                return Ok(UiActionResult::new()
                    .close_sheet()
                    .toast(UiTone::Warning, ce.message()));
            }
            Err(Err(err)) => return Err(err),
        };
        // Always compare fingerprints against fresh state before running commands;
        // update the already-open confirmation sheet in place without stacking another sheet.
        if fresh.fingerprint() != expected_fp {
            return Ok(build_plan_sheet_patch(&change, &fresh, false, false, lang).toast(
                UiTone::Warning,
                pick_zh_tw(
                    lang,
                    "Firewall state changed — review updated plan before applying.",
                    "防火墙状态已变更，请先检查更新后的方案再应用。",
                    "防火牆狀態已變更，請先檢視更新後的方案再套用。",
                ),
            ));
        }
        execute_plan(&probe, &change, &fresh, keep_open, true, preferred_zone, lang)
    }

    impl ApiGuest for FirewallPlugin {
        fn get_status(kind: Option<String>) -> Result<String, Error> {
            let probe = probe_firewall()?;
            if !probe.is_linux() {
                return serde_json::to_string(&json!({
                    "available": false,
                    "reason": "unsupported_platform",
                    "probe": probe,
                }))
                .map_err(|e| Error::Internal(e.to_string()));
            }
            if probe.preferred().is_none() {
                return serde_json::to_string(&json!({
                    "available": false,
                    "reason": "none_installed",
                    "probe": probe,
                }))
                .map_err(|e| Error::Internal(e.to_string()));
            }
            let requested = kind.as_deref().and_then(FirewallKind::from_str_opt);
            let accesses = probe.accesses();
            let (chosen, snap) = read_snapshot(&probe, requested)?;
            let body = match snap {
                LoadedSnapshot::Ufw(s) => json!({
                    "available": true,
                    "kind": chosen.as_str(),
                    "probe": probe,
                    "accesses": accesses,
                    "ufw": s,
                }),
                LoadedSnapshot::Firewalld(s) => json!({
                    "available": true,
                    "kind": chosen.as_str(),
                    "probe": probe,
                    "accesses": accesses,
                    "drifted": s.drifted(),
                    "firewalld": s,
                }),
            };
            serde_json::to_string(&body).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    impl UiGuest for FirewallPlugin {
        fn spec() -> Result<String, Error> {
            build_spec(Lang::from_tag(&sbm::app::host::locale()))
                .to_json()
                .map_err(|e| Error::Internal(e.to_string()))
        }

        fn action(action_id: String, payload: String) -> Result<String, Error> {
            let lang = Lang::from_tag(&sbm::app::host::locale());
            let body: Value = if payload.trim().is_empty() {
                json!({})
            } else {
                serde_json::from_str(&payload)
                    .map_err(|e| Error::InvalidArgument(format!("invalid JSON payload: {e}")))?
            };

            let result = match action_id.as_str() {
                "load" | "switch_kind" => handle_load(&body, lang)?,
                "load_ufw" => handle_load(&json!({ "kind": "ufw" }), lang)?,
                "load_firewalld" => handle_load(&json!({ "kind": "firewalld" }), lang)?,
                "select_zone" => {
                    let zone = body.get("zone").and_then(Value::as_str).unwrap_or("");
                    let needs_reload = body
                        .get("needsReload")
                        .and_then(Value::as_bool)
                        .unwrap_or(false);
                    if needs_reload {
                        let mut next =
                            handle_load(&json!({ "kind": "firewalld", "fwdZone": zone }), lang)?;
                        next = next.close_sheet();
                        next
                    } else {
                        let banner = body
                            .get("banner")
                            .and_then(Value::as_str)
                            .unwrap_or(zone);
                        let target_key = body
                            .get("targetKey")
                            .and_then(Value::as_str)
                            .unwrap_or("default_target");
                        let masquerade = body
                            .get("masquerade")
                            .and_then(Value::as_bool)
                            .unwrap_or(false);
                        UiActionResult::new()
                            .set("fwdZone", zone)
                            .set("fwdZoneBanner", banner)
                            .set("fwdZoneTarget", target_key)
                            .set("fwdZoneMasquerade", masquerade)
                            .close_sheet()
                    }
                }
                "open_add" => {
                    let kind = body.get("kind").and_then(Value::as_str).unwrap_or("");
                    let needs_root = body
                        .get("needsRoot")
                        .and_then(Value::as_bool)
                        .unwrap_or(false);
                    if needs_root {
                        UiActionResult::new().toast(
                            UiTone::Warning,
                            pick_zh_tw(
                                lang,
                                "Authenticate as root first.",
                                "请先完成 root 认证。",
                                "請先完成 root 驗證。",
                            ),
                        )
                    } else {
                        match kind {
                            "ufw" => UiActionResult::new().open_sheet("ufw_add"),
                            "firewalld" => UiActionResult::new().open_sheet("fwd_add"),
                            _ => UiActionResult::new().toast(
                                UiTone::Warning,
                                pick_zh_tw(
                                    lang,
                                    "No supported firewall active.",
                                    "当前无受支持的可用防火墙。",
                                    "目前無受支援的可用防火牆。",
                                ),
                            ),
                        }
                    }
                }
                "propose" => handle_propose(&body, lang)?,
                "apply_plan" => handle_apply_plan(&body, lang)?,
                other => {
                    return Err(Error::InvalidArgument(format!("unknown action: {other}")));
                }
            };
            result.to_json().map_err(|e| Error::Internal(e.to_string()))
        }

        fn card() -> Result<String, Error> {
            let lang = Lang::from_tag(&sbm::app::host::locale());
            // Non-root probe only so server detail cards never trigger a sudo prompt.
            let probe = probe_firewall()?;
            if !probe.is_linux() {
                return serde_json::to_string(&UiNode::hidden())
                    .map_err(|e| Error::Internal(e.to_string()));
            }
            let Some(kind) = probe.preferred() else {
                return serde_json::to_string(&UiNode::hidden())
                    .map_err(|e| Error::Internal(e.to_string()));
            };
            let (state_label, badge_tone) = match (kind, probe.ufw, probe.firewalld) {
                (FirewallKind::Ufw, Some(true), _) | (FirewallKind::Firewalld, _, Some(true)) => {
                    (pick_zh_tw(lang, "Active", "已启用", "已啟用"), UiTone::Success)
                }
                (FirewallKind::Ufw, Some(false), _) | (FirewallKind::Firewalld, _, Some(false)) => {
                    (pick_zh_tw(lang, "Inactive", "未启用", "未啟用"), UiTone::Neutral)
                }
                _ => (pick_zh_tw(lang, "Unknown", "未知", "未知"), UiTone::Neutral),
            };
            let mut children = vec![UiNode::row_between(
                8.0,
                vec![
                    UiNode::badge(format!("{} · {state_label}", kind.as_str()))
                        .icon("shield")
                        .tone(badge_tone)
                        .build(),
                    UiNode::text(if probe.has_both() {
                        "ufw + firewalld"
                    } else {
                        ""
                    })
                    .style("caption")
                    .build(),
                ],
            )];
            if probe.both_active() {
                children.push(
                    UiNode::banner(pick_zh_tw(lang, "CONFLICT", "冲突", "衝突"))
                        .icon("warning")
                        .title(pick_zh_tw(
                            lang,
                            "Both ufw and firewalld are active",
                            "ufw 与 firewalld 同时处于启用状态",
                            "ufw 與 firewalld 同時處於啟用狀態",
                        ))
                        .tone(UiTone::Warning)
                        .build(),
                );
            }
            let node = UiNode::column(8.0, children);
            serde_json::to_string(&node).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    export!(FirewallPlugin);
}

#[cfg(test)]
mod tests {
    use super::*;
    use model::change::ufw_plan;
    use model::{parse_probe, ufw};

    #[test]
    fn spec_stays_within_host_limits() {
        let spec = build_spec(Lang::En);
        assert!(
            spec.initial_state.len() <= 64,
            "too many initial_state keys: {}",
            spec.initial_state.len()
        );
        assert!(
            spec.derived.len() <= 32,
            "too many derived nodes: {}",
            spec.derived.len()
        );
        let encoded = spec.to_json().expect("serialize spec");
        let roundtrip: UiSpec = serde_json::from_str(&encoded).expect("deserialize spec");
        assert_eq!(roundtrip, spec);
    }

    #[test]
    fn ufw_patch_and_plan_sheet_format_lockout_warnings() {
        let probe = parse_probe(
            "SrvBoxFw.Os\tLinux\nSrvBoxFw.Ufw\tyes\nSrvBoxFw.Uid\t0\nSrvBoxFw.Ssh\t10.0.0.5 54321 10.0.0.1 22\n",
        );
        let snap = ufw::parse(
            "SrvBoxUfw.Version\tufw 0.36.2\n\
             SrvBoxUfw.Status\tStatus: active\n\
             SrvBoxUfw.Defaults\n\
             IPV6=yes\n\
             DEFAULT_INPUT_POLICY=DROP\n\
             DEFAULT_OUTPUT_POLICY=ACCEPT\n\
             SrvBoxUfw.Conf\n\
             LOGLEVEL=low\n\
             SrvBoxUfw.V4\n\
             ### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in\n\
             SrvBoxUfw.V6\n\
             ### tuple ### allow tcp 22 ::/0 any ::/0 in\n\
             SrvBoxUfw.Apps\n",
        )
        .expect("parse ufw");
        let accesses = probe.accesses();
        let patch = build_ufw_patch(&probe, &snap, &accesses, Lang::En);
        assert_eq!(patch.patch["statusBadge"], json!("ufw 0.36.2 · Active"));
        assert_eq!(patch.patch["ufwRules"].as_array().unwrap().len(), 1);

        let change = FirewallChange::Ufw(UfwChange::DeleteRule {
            tuples: snap.rules[0].tuples.clone(),
        });
        let plan = ufw_plan(
            &snap,
            &UfwChange::DeleteRule {
                tuples: snap.rules[0].tuples.clone(),
            },
            &accesses,
        )
        .expect("plan");
        let sheet_patch = build_plan_sheet_patch(&change, &plan, false, true, Lang::En);
        assert_eq!(sheet_patch.patch["planHasKeepOpen"], json!(true));
        assert_eq!(sheet_patch.patch["planKeepOpen"], json!(true));
        assert!(
            sheet_patch.patch["planCommandsWithKeepOpen"]
                .as_str()
                .unwrap()
                .contains("ufw prepend allow")
        );
        assert!(
            !sheet_patch.patch["planCommandsWithoutKeepOpen"]
                .as_str()
                .unwrap()
                .contains("ufw prepend allow")
        );
        assert!(
            sheet_patch.patch["planWarningDetail"]
                .as_str()
                .unwrap()
                .contains("Blocked")
        );
    }
}
