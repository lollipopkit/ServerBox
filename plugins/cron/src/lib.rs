//! Standalone `serverbox.cron` pilot plugin for ServerBox App & Monitor.
//!
//! Zero host crate dependencies (`sbm_parser` is NOT imported): crontab parsing,
//! validation, schedule summarization, next-run calculation, and lossless
//! serialization live entirely inside this `wasm32-wasip2` plugin.

pub mod crontab;

use sbm_plugin_sdk::{
    UiActionSpec, UiConfirmSpec, UiDerived, UiDerivedOp, UiFabSpec, UiHeaderAction,
    UiItemMenuAction, UiNode, UiSheetSpec, UiSpec, UiTone,
    i18n::{Lang, pick_zh_tw},
};
use serde_json::json;

fn open_editor_from_row() -> UiActionSpec {
    UiActionSpec::open_sheet("editor")
        .with_from_row("editingId", "id")
        .with_from_row("draftSchedule", "schedule")
        .with_from_row("draftCommand", "command")
        .with_from_row("draftComment", "comment")
        .with_from_row("draftEnabled", "enabled")
}

fn task_menu_actions(lang: Lang) -> Vec<UiItemMenuAction> {
    vec![
        UiItemMenuAction::new(
            pick_zh_tw(lang, "Run now", "立即运行", "立即執行"),
            UiActionSpec::remote("run_now").with_from_row("id", "id"),
        )
        .icon("play_arrow"),
        UiItemMenuAction::new(
            pick_zh_tw(lang, "Edit", "编辑", "編輯"),
            open_editor_from_row(),
        )
        .icon("edit"),
        UiItemMenuAction::new(
            pick_zh_tw(lang, "Delete", "删除", "刪除"),
            UiActionSpec::remote("delete")
                .with_from_row("id", "id")
                .with_confirm(
                    UiConfirmSpec::new(
                        pick_zh_tw(lang, "Delete task", "删除任务", "刪除工作"),
                        pick_zh_tw(
                            lang,
                            "Remove `{{schedule}} {{command}}` from crontab?",
                            "要从 crontab 中移除 `{{schedule}} {{command}}` 吗？",
                            "要從 crontab 中移除 `{{schedule}} {{command}}` 嗎？",
                        ),
                    )
                    .confirm_label(pick_zh_tw(lang, "Delete", "删除", "刪除"))
                    .destructive(true),
                ),
        )
        .icon("delete")
        .destructive(true),
    ]
}

fn build_task_list(id: &str, items_key: &str, with_disabled_tag: bool, lang: Lang) -> UiNode {
    let mut list = UiNode::item_list(id, items_key, "id", "summary")
        .subtitle_field("command")
        .subtitle_prefix("$")
        .subtitle_monospace(true)
        .badge_field("schedule")
        .meta_field("nextRun")
        .enabled_field("enabled")
        .toggle_action(
            UiActionSpec::remote("set_enabled")
                .with_from_row("id", "id")
                .with_from_row("enabled", "__value"),
        )
        .row_action(open_editor_from_row())
        .menu_actions(task_menu_actions(lang));
    if with_disabled_tag {
        list = list.tag_field("disabledTag");
    }
    list.build()
}

/// Builds the reactive `UiSpec` matching ServerBox's native `ScheduledTasksPage`:
/// compact user/summary bar, next-run highlight banner,
/// enabled/disabled grouped task cards with inline switch and context menu,
/// preserved-lines collapsible block, AppBar raw crontab preview, and primary add action.
pub fn build_spec(lang: Lang) -> UiSpec {
    let root = UiNode::column(
        10.0,
        vec![
            UiNode::row_between(
                8.0,
                vec![
                    UiNode::badge_bound("user")
                        .icon("person")
                        .tone(UiTone::Primary)
                        .build(),
                    UiNode::text_bound("summaryText").style("caption").build(),
                ],
            ),
            UiNode::cond("totalCount")
                .truthy(true)
                .then(vec![UiNode::search_bar(
                    "search",
                    "search",
                    pick_zh_tw(lang, "Filter tasks...", "筛选任务...", "篩選工作..."),
                )])
                .build(),
            UiNode::cond("nextRunTitle")
                .truthy(true)
                .then(vec![
                    UiNode::banner(pick_zh_tw(lang, "Next run", "下次运行", "下次執行"))
                        .icon("alarm")
                        .title_key("nextRunTitle")
                        .trailing_key("nextRunWhen")
                        .monospace(true)
                        .tone(UiTone::Primary)
                        .build(),
                ])
                .build(),
            UiNode::cond("visibleCount")
                .truthy(false)
                .then(vec![UiNode::empty(
                    pick_zh_tw(lang, "No scheduled tasks", "暂无定时任务", "尚無排程工作"),
                    Some("alarm_off"),
                )])
                .build(),
            UiNode::cond("enabledCount")
                .truthy(true)
                .then(vec![
                    UiNode::section_header_bound(
                        pick_zh_tw(lang, "Enabled", "已启用", "已啟用"),
                        "enabledCount",
                    ),
                    build_task_list("enabled_tasks", "enabledTasks", false, lang),
                ])
                .build(),
            UiNode::cond("disabledCount")
                .truthy(true)
                .then(vec![
                    UiNode::section_header_bound(
                        pick_zh_tw(lang, "Disabled", "已停用", "已停用"),
                        "disabledCount",
                    ),
                    build_task_list("disabled_tasks", "disabledTasks", true, lang),
                ])
                .build(),
            UiNode::cond("preservedCount")
                .truthy(true)
                .then(vec![
                    UiNode::expand(
                        pick_zh_tw(lang, "Preserved lines", "保留行", "保留行"),
                        vec![UiNode::log_view_bound("preservedLines")],
                    )
                    .subtitle_key("preservedSubtitle")
                    .icon("notes")
                    .build(),
                ])
                .build(),
        ],
    );

    let editor_sheet = UiSheetSpec::new(
        pick_zh_tw(lang, "Scheduled task", "定时任务", "排程工作"),
        UiNode::column(
            10.0,
            vec![
                UiNode::input("draft_schedule")
                    .label(pick_zh_tw(
                        lang,
                        "Schedule (5 fields or @daily / @reboot)",
                        "执行周期（5 个字段或 @daily / @reboot）",
                        "執行週期（5 個欄位或 @daily / @reboot）",
                    ))
                    .placeholder("*/5 * * * *")
                    .bind("draftSchedule")
                    .build(),
                UiNode::input("draft_command")
                    .label(pick_zh_tw(lang, "Command", "命令", "命令"))
                    .placeholder("/usr/local/bin/backup.sh")
                    .bind("draftCommand")
                    .build(),
                UiNode::input("draft_comment")
                    .label(pick_zh_tw(lang, "Comment", "备注", "備註"))
                    .placeholder(pick_zh_tw(lang, "Optional note", "可选备注", "選填備註"))
                    .bind("draftComment")
                    .build(),
                UiNode::switch("draft_enabled", pick_zh_tw(lang, "Enabled", "启用", "啟用"))
                    .value(true)
                    .bind("draftEnabled")
                    .build(),
            ],
        ),
    )
    .submit(
        pick_zh_tw(lang, "Save", "保存", "儲存"),
        UiActionSpec::remote("save").with_send_keys([
            "editingId",
            "draftSchedule",
            "draftCommand",
            "draftComment",
            "draftEnabled",
        ]),
    );

    let raw_sheet = UiSheetSpec::new(
        pick_zh_tw(lang, "Raw crontab", "原始 crontab", "原始 crontab"),
        UiNode::log_view_bound("rawLines"),
    );

    UiSpec::new(root)
        .state("user", "crontab")
        .state("summaryText", "")
        .state("tasks", json!([]))
        .state("search", "")
        .state("nextRunTitle", "")
        .state("nextRunWhen", "")
        .state("preservedLines", json!([]))
        .state("preservedSubtitle", "")
        .state("rawLines", json!(["#"]))
        .state("editingId", "")
        .state("draftSchedule", "0 * * * *")
        .state("draftCommand", "")
        .state("draftComment", "")
        .state("draftEnabled", true)
        .derived(
            UiDerived::new("visibleTasks", "tasks").op(UiDerivedOp::search(
                "search",
                ["command", "schedule", "summary", "comment"],
            )),
        )
        .derived(
            UiDerived::new("enabledTasks", "visibleTasks")
                .op(UiDerivedOp::filter_eq("status").with_value("Active")),
        )
        .derived(
            UiDerived::new("disabledTasks", "visibleTasks")
                .op(UiDerivedOp::filter_eq("status").with_value("Paused")),
        )
        .derived(UiDerived::new("totalCount", "tasks").op(UiDerivedOp::count()))
        .derived(UiDerived::new("visibleCount", "visibleTasks").op(UiDerivedOp::count()))
        .derived(UiDerived::new("enabledCount", "enabledTasks").op(UiDerivedOp::count()))
        .derived(UiDerived::new("disabledCount", "disabledTasks").op(UiDerivedOp::count()))
        .derived(UiDerived::new("preservedCount", "preservedLines").op(UiDerivedOp::count()))
        .sheet("editor", editor_sheet)
        .sheet("raw", raw_sheet)
        .header_action(UiHeaderAction::new(
            "raw",
            pick_zh_tw(lang, "Raw", "原文", "原文"),
            "code",
            UiActionSpec::open_sheet("raw"),
        ))
        .fab(UiFabSpec::new(
            pick_zh_tw(lang, "Add task", "添加任务", "新增工作"),
            "alarm_add",
            UiActionSpec::open_sheet("editor")
                .with_set("editingId", "")
                .with_set("draftSchedule", "0 * * * *")
                .with_set("draftCommand", "")
                .with_set("draftComment", "")
                .with_set("draftEnabled", true),
        ))
        .init_action("load")
        .refresh_action("load")
}

#[cfg(test)]
mod spec_tests {
    use super::*;

    #[test]
    fn reactive_spec_serializes_cleanly() {
        let json = build_spec(Lang::En).to_json().expect("serialize spec");
        assert!(json.contains("\"initAction\":\"load\""));
        assert!(json.contains("\"itemList\""));
        assert!(json.contains("\"sectionHeader\""));
        assert!(json.contains("\"editor\""));
        assert!(json.contains("\"raw\""));
        assert!(build_spec(Lang::Zh).to_json().unwrap().contains("定时任务"));
    }
}

#[cfg(target_arch = "wasm32")]
mod guest {
    wit_bindgen::generate!({
        path: ["../../crates/sbm_app_runtime/wit", "wit"],
        world: "serverbox:cron/cron",
        generate_all,
    });

    use crate::build_spec;
    use crate::crontab::{
        CrontabDoc, WallClock, is_missing_crontab_error, render_crontab_command_for_sh,
    };
    use exports::serverbox::cron::api::Guest as ApiGuest;
    use exports::serverbox::cron::jobs::Guest as JobsGuest;
    use exports::sbm::app::ui::Guest as UiGuest;
    use sbm::app::types::Error;
    use sbm::app::{host, job, shell};
    use sbm_plugin_sdk::i18n::{Lang, pick_zh_tw};
    use sbm_plugin_sdk::{UiActionResult, UiNode, UiTone};
    use serde_json::{Value, json};

    struct CronPlugin;

    fn read_crontab() -> Result<CrontabDoc, Error> {
        let out = shell::exec("LC_ALL=C crontab -l", None)?;
        if out.status != 0 {
            let err = String::from_utf8_lossy(&out.stderr);
            if is_missing_crontab_error(&err) {
                return Ok(CrontabDoc::default());
            }
            let detail = err.trim();
            return Err(Error::Internal(if detail.is_empty() {
                format!("crontab -l exited with {}", out.status)
            } else {
                detail.to_string()
            }));
        }
        let text = String::from_utf8_lossy(&out.stdout);
        Ok(CrontabDoc::parse(&text))
    }

    fn read_host_meta() -> (String, Option<WallClock>) {
        let Ok(out) = shell::exec("LC_ALL=C id -un && date '+%Y %m %d %H %M %w'", None) else {
            return ("crontab".into(), None);
        };
        if out.status != 0 {
            return ("crontab".into(), None);
        }
        let text = String::from_utf8_lossy(&out.stdout);
        let mut lines = text.lines().map(str::trim).filter(|l| !l.is_empty());
        let user = lines.next().unwrap_or("crontab").to_string();
        let clock = lines.next().and_then(WallClock::parse);
        (user, clock)
    }

    fn write_crontab(doc: &CrontabDoc, previous_raw: &str) -> Result<(), Error> {
        if !previous_raw.is_empty() {
            match shell::exec(
                "[ -d \"$HOME\" ] && umask 077 && tmp=\"$(mktemp \"$HOME/.crontab.sbm-bak.XXXXXX\")\" && { cat > \"$tmp\" && chmod 600 \"$tmp\" && mv -f \"$tmp\" \"$HOME/.crontab.sbm-bak\" || { rc=$?; rm -f \"$tmp\"; exit $rc; }; }",
                Some(previous_raw.as_bytes()),
            ) {
                Ok(bak) if bak.status != 0 => {
                    host::log(
                        host::Level::Warn,
                        &format!("crontab backup exited with {}", bak.status),
                    );
                }
                Err(err) => {
                    host::log(host::Level::Warn, &format!("crontab backup failed: {err:?}"));
                }
                Ok(_) => {}
            }
        }
        let serialized = doc.serialize();
        let out = shell::exec("crontab -", Some(serialized.as_bytes()))?;
        if out.status != 0 {
            let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
            return Err(Error::Internal(if err.is_empty() {
                format!("crontab exited with {}", out.status)
            } else {
                err
            }));
        }
        Ok(())
    }

    fn build_snapshot(doc: &CrontabDoc, lang: Lang) -> UiActionResult {
        let (user, clock) = read_host_meta();
        let tasks = doc.tasks_at_lang(clock, lang);
        let enabled_count = tasks.iter().filter(|t| t.enabled).count();
        let total = tasks.len();
        let summary_text = match lang {
            Lang::Zh => format!("{enabled_count} 已启用 · 共 {total} 项"),
            Lang::ZhTw => format!("{enabled_count} 已啟用 · 共 {total} 項"),
            _ => format!("{enabled_count} enabled · {total} total"),
        };

        let soonest = tasks
            .iter()
            .filter(|t| t.enabled)
            .filter_map(|t| t.next_epoch_min.map(|m| (m, t)))
            .min_by_key(|(m, _)| *m)
            .map(|(_, t)| t);
        let (next_title, next_when) = match soonest {
            Some(t) => (format!("{} · {}", t.schedule, t.command), t.next_run.clone()),
            None => (String::new(), String::new()),
        };

        let preserved = doc.preserved_lines();
        let preserved_sub = if preserved.is_empty() {
            String::new()
        } else {
            let count = preserved.len();
            match lang {
                Lang::Zh => format!("{count} 行在保存时原样保留"),
                Lang::ZhTw => format!("{count} 行在儲存時原樣保留"),
                _ => format!("{count} preserved verbatim on save"),
            }
        };
        let raw_text = doc.serialize();
        let raw_lines: Vec<String> = if raw_text.trim().is_empty() {
            vec!["#".into()]
        } else {
            raw_text.lines().map(ToOwned::to_owned).collect()
        };

        UiActionResult::new()
            .set("user", user)
            .set("summaryText", summary_text)
            .set("tasks", serde_json::to_value(&tasks).unwrap_or_else(|_| json!([])))
            .set("nextRunTitle", next_title)
            .set("nextRunWhen", next_when)
            .set("preservedLines", json!(preserved))
            .set("preservedSubtitle", preserved_sub)
            .set("rawLines", json!(raw_lines))
    }

    fn arg_task_id(args: &Value) -> &str {
        args["id"]
            .as_str()
            .filter(|s| !s.is_empty())
            .or_else(|| args["selectedId"].as_str())
            .unwrap_or_default()
    }

    impl ApiGuest for CronPlugin {
        fn list_tasks() -> Result<String, Error> {
            let doc = read_crontab()?;
            let (_, clock) = read_host_meta();
            serde_json::to_string(&doc.tasks_at(clock)).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    impl JobsGuest for CronPlugin {
        fn run_task(command: String) -> Result<i32, Error> {
            let lang = Lang::from_tag(&host::locale());
            let trimmed = command.trim();
            if trimmed.is_empty() {
                return Err(Error::InvalidArgument("command cannot be empty".into()));
            }
            let rendered = render_crontab_command_for_sh(trimmed);
            job::line(&match lang {
                Lang::Zh => format!("正在运行: {trimmed}"),
                Lang::ZhTw => format!("正在執行: {trimmed}"),
                _ => format!("Running: {trimmed}"),
            });
            let status = job::run(&rendered)?;
            job::line(&match lang {
                Lang::Zh => format!("已退出，状态码 {status}"),
                Lang::ZhTw => format!("已退出，狀態碼 {status}"),
                _ => format!("Exited with status {status}"),
            });
            Ok(status)
        }
    }

    impl UiGuest for CronPlugin {
        fn spec() -> Result<String, Error> {
            build_spec(Lang::from_tag(&host::locale()))
                .to_json()
                .map_err(|e| Error::Internal(e.to_string()))
        }

        fn action(action_id: String, payload: String) -> Result<String, Error> {
            let lang = Lang::from_tag(&host::locale());
            let args: Value = serde_json::from_str(&payload).unwrap_or_else(|_| json!({}));
            let res = match action_id.as_str() {
                "load" => {
                    let doc = read_crontab()?;
                    build_snapshot(&doc, lang)
                }
                "save" => {
                    let editing_id = args["editingId"].as_str().filter(|s| !s.is_empty());
                    let schedule = args["draftSchedule"].as_str().unwrap_or_default();
                    let command = args["draftCommand"].as_str().unwrap_or_default();
                    let comment = args["draftComment"].as_str().unwrap_or_default();
                    let enabled = args["draftEnabled"].as_bool().unwrap_or(true);
                    let mut doc = read_crontab()?;
                    let prev = doc.serialize();
                    doc.upsert(editing_id, schedule, command, comment, enabled)
                        .map_err(Error::InvalidArgument)?;
                    write_crontab(&doc, &prev)?;
                    build_snapshot(&doc, lang).close_sheet().toast(
                        UiTone::Success,
                        pick_zh_tw(lang, "Saved", "已保存", "已儲存"),
                    )
                }
                "set_enabled" => {
                    let id = arg_task_id(&args);
                    let target = args["enabled"]
                        .as_bool()
                        .ok_or_else(|| Error::InvalidArgument("missing boolean 'enabled'".into()))?;
                    let mut doc = read_crontab()?;
                    let prev = doc.serialize();
                    let (enabled, _) =
                        doc.set_enabled(id, target).map_err(Error::FailedPrecondition)?;
                    write_crontab(&doc, &prev)?;
                    build_snapshot(&doc, lang).toast(
                        UiTone::Success,
                        if enabled {
                            pick_zh_tw(lang, "Enabled", "已启用", "已啟用")
                        } else {
                            pick_zh_tw(lang, "Disabled", "已停用", "已停用")
                        },
                    )
                }
                "toggle" => {
                    let id = arg_task_id(&args);
                    let mut doc = read_crontab()?;
                    let prev = doc.serialize();
                    let (enabled, _) = doc.toggle(id).map_err(Error::FailedPrecondition)?;
                    write_crontab(&doc, &prev)?;
                    build_snapshot(&doc, lang).toast(
                        UiTone::Info,
                        if enabled {
                            pick_zh_tw(lang, "Enabled", "已启用", "已啟用")
                        } else {
                            pick_zh_tw(lang, "Disabled", "已停用", "已停用")
                        },
                    )
                }
                "delete" => {
                    let id = arg_task_id(&args);
                    let mut doc = read_crontab()?;
                    let prev = doc.serialize();
                    doc.delete(id).map_err(Error::FailedPrecondition)?;
                    write_crontab(&doc, &prev)?;
                    build_snapshot(&doc, lang).toast(
                        UiTone::Warning,
                        pick_zh_tw(lang, "Deleted", "已删除", "已刪除"),
                    )
                }
                "run_now" => {
                    let id = arg_task_id(&args);
                    let doc = read_crontab()?;
                    let task = doc.find_task_lang(id, lang).map_err(Error::FailedPrecondition)?;
                    UiActionResult::new().run_job(
                        "runTask",
                        Some(json!({ "command": task.command })),
                        Some(match lang {
                            Lang::Zh => format!("定时任务 · {}", task.summary),
                            Lang::ZhTw => format!("排程工作 · {}", task.summary),
                            _ => format!("Cron · {}", task.summary),
                        }),
                    )
                }
                other => return Err(Error::InvalidArgument(format!("unknown action: {other}"))),
            };
            res.to_json().map_err(|e| Error::Internal(e.to_string()))
        }

        fn card() -> Result<String, Error> {
            let lang = Lang::from_tag(&host::locale());
            let doc = read_crontab()?;
            let (_, clock) = read_host_meta();
            let tasks = doc.tasks_at_lang(clock, lang);
            let active = tasks.iter().filter(|t| t.enabled).count();
            let soonest = tasks
                .iter()
                .filter(|t| t.enabled)
                .filter_map(|t| t.next_epoch_min.map(|m| (m, t)))
                .min_by_key(|(m, _)| *m)
                .map(|(_, t)| t);
            let mut children = vec![UiNode::row(
                10.0,
                vec![
                    UiNode::stat(pick_zh_tw(lang, "Enabled", "已启用", "已啟用"))
                        .value(active.to_string())
                        .tone(UiTone::Success)
                        .build(),
                    UiNode::stat(pick_zh_tw(lang, "Total", "总计", "總計"))
                        .value(tasks.len().to_string())
                        .tone(UiTone::Neutral)
                        .build(),
                ],
            )];
            if let Some(next) = soonest {
                children.push(
                    UiNode::banner(pick_zh_tw(lang, "Next run", "下次运行", "下次執行"))
                        .icon("alarm")
                        .title(format!("{} · {}", next.schedule, next.command))
                        .trailing(next.next_run.clone())
                        .monospace(true)
                        .tone(UiTone::Primary)
                        .build(),
                );
            }
            let node = UiNode::column(8.0, children);
            serde_json::to_string(&node).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    export!(CronPlugin);
}
