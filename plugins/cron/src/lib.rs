//! Standalone `serverbox.cron` pilot plugin for ServerBox App & Monitor.
//!
//! Zero host crate dependencies (`sbm_parser` is NOT imported): crontab parsing,
//! validation, schedule summarization, next-run calculation, and lossless
//! serialization live entirely inside this `wasm32-wasip2` plugin.

pub mod crontab;
mod l10n {
    sbm_plugin_sdk::define_l10n!("l10n.toml");
}

use l10n::L10n;
use sbm_plugin_sdk::{
    UiActionSpec, UiConfirmSpec, UiDerived, UiDerivedOp, UiFabSpec, UiHeaderAction,
    UiItemMenuAction, UiNode, UiSheetSpec, UiSpec, UiTone,
    i18n::Lang,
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
    let t = L10n(lang);
    let c = t.common();
    vec![
        UiItemMenuAction::new(
            c.run_now(),
            UiActionSpec::remote("run_now").with_from_row("id", "id"),
        )
        .icon("play_arrow"),
        UiItemMenuAction::new(c.edit(), open_editor_from_row()).icon("edit"),
        UiItemMenuAction::new(
            c.delete(),
            UiActionSpec::remote("delete")
                .with_from_row("id", "id")
                .with_confirm(
                    UiConfirmSpec::new(
                        t.delete_task(),
                        t.confirm_delete_message("{{schedule}}", "{{command}}"),
                    )
                    .confirm_label(c.delete())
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
    let t = L10n(lang);
    let c = t.common();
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
                    t.filter_placeholder(),
                )])
                .build(),
            UiNode::cond("nextRunTitle")
                .truthy(true)
                .then(vec![
                    UiNode::banner(t.next_run())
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
                .then(vec![UiNode::empty(t.no_tasks(), Some("alarm_off"))])
                .build(),
            UiNode::cond("enabledCount")
                .truthy(true)
                .then(vec![
                    UiNode::section_header_bound(c.enabled(), "enabledCount"),
                    build_task_list("enabled_tasks", "enabledTasks", false, lang),
                ])
                .build(),
            UiNode::cond("disabledCount")
                .truthy(true)
                .then(vec![
                    UiNode::section_header_bound(c.disabled(), "disabledCount"),
                    build_task_list("disabled_tasks", "disabledTasks", true, lang),
                ])
                .build(),
            UiNode::cond("preservedCount")
                .truthy(true)
                .then(vec![
                    UiNode::expand(
                        t.preserved_lines(),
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
        t.scheduled_task(),
        UiNode::column(
            10.0,
            vec![
                UiNode::input("draft_schedule")
                    .label(t.schedule_label())
                    .placeholder("*/5 * * * *")
                    .bind("draftSchedule")
                    .build(),
                UiNode::input("draft_command")
                    .label(c.command())
                    .placeholder("/usr/local/bin/backup.sh")
                    .bind("draftCommand")
                    .build(),
                UiNode::input("draft_comment")
                    .label(c.comment())
                    .placeholder(t.comment_placeholder())
                    .bind("draftComment")
                    .build(),
                UiNode::switch("draft_enabled", c.enable())
                    .value(true)
                    .bind("draftEnabled")
                    .build(),
            ],
        ),
    )
    .submit(
        c.save(),
        UiActionSpec::remote("save").with_send_keys([
            "editingId",
            "draftSchedule",
            "draftCommand",
            "draftComment",
            "draftEnabled",
        ]),
    );

    let raw_sheet = UiSheetSpec::new(t.raw_crontab(), UiNode::log_view_bound("rawLines"));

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
            t.raw(),
            "code",
            UiActionSpec::open_sheet("raw"),
        ))
        .fab(UiFabSpec::new(
            t.add_task(),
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
        assert!(json.contains("`{{schedule}} {{command}}`"));
        for lang in Lang::ALL {
            let msg = L10n(lang).confirm_delete_message("{{schedule}}", "{{command}}");
            assert!(msg.contains("`{{schedule}} {{command}}`"), "{lang:?}: {msg}");
        }
        assert!(build_spec(Lang::Zh).to_json().unwrap().contains("定时任务"));
        assert!(build_spec(Lang::Ja).to_json().unwrap().contains("スケジュールタスク"));
        assert!(build_spec(Lang::De).to_json().unwrap().contains("Geplante Aufgabe"));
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
    use crate::crontab::{CrontabDoc, WallClock, is_missing_crontab_error};
    use crate::l10n::L10n;
    use exports::serverbox::cron::api::Guest as ApiGuest;
    use exports::serverbox::cron::jobs::Guest as JobsGuest;
    use exports::sbm::app::ui::Guest as UiGuest;
    use sbm::app::types::Error;
    use sbm::app::{host, job, shell};
    use sbm_plugin_sdk::i18n::Lang;
    use sbm_plugin_sdk::{UiActionResult, UiNode, UiTone};
    use serde_json::{Value, json};

    fn current_lang() -> Lang {
        Lang::from_tag(&host::locale())
    }

    struct CronPlugin;

    fn read_crontab() -> Result<CrontabDoc, Error> {
        Ok(CrontabDoc::parse(&String::from_utf8_lossy(&read_bytes()?)))
    }

    /// To be written back, with the text it was read from. Refused when that is
    /// not all UTF-8: what was read instead of the rest would be written there.
    fn read_to_edit(lang: Lang) -> Result<(CrontabDoc, String), Error> {
        let raw = String::from_utf8(read_bytes()?).map_err(|_| not_utf8(lang))?;
        Ok((CrontabDoc::parse(&raw), raw))
    }

    fn not_utf8(lang: Lang) -> Error {
        Error::FailedPrecondition(L10n(lang).err_not_utf8().into())
    }

    fn read_bytes() -> Result<Vec<u8>, Error> {
        let out = shell::exec("LC_ALL=C crontab -l", None)?;
        if out.status != 0 {
            let err = String::from_utf8_lossy(&out.stderr);
            if is_missing_crontab_error(&err) {
                return Ok(Vec::new());
            }
            let detail = err.trim();
            return Err(Error::Internal(if detail.is_empty() {
                format!("crontab -l exited with {}", out.status)
            } else {
                detail.to_string()
            }));
        }
        Ok(out.stdout)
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
        let t = L10n(lang);
        let (user, clock) = read_host_meta();
        let tasks = doc.tasks_at_lang(clock, lang);
        let enabled_count = tasks.iter().filter(|t| t.enabled).count();
        let total = tasks.len();
        let summary_text = t.summary_counts(enabled_count, total);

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
            t.preserved_subtitle(preserved.len())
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
        fn run_task(id: String) -> Result<i32, Error> {
            let lang = current_lang();
            let t = L10n(lang);
            let doc = read_crontab()?;
            let task = doc.find_task_lang(&id, lang).map_err(Error::FailedPrecondition)?;
            let script = doc.script_of(&task);
            if script.contains(char::REPLACEMENT_CHARACTER) {
                return Err(not_utf8(lang));
            }
            job::line(&t.job_running(&task.command));
            let status = job::run(&script)?;
            job::line(&t.job_exited(status));
            Ok(status)
        }
    }

    impl UiGuest for CronPlugin {
        fn spec() -> Result<String, Error> {
            build_spec(current_lang())
                .to_json()
                .map_err(|e| Error::Internal(e.to_string()))
        }

        fn action(action_id: String, payload: String) -> Result<String, Error> {
            let lang = current_lang();
            let t = L10n(lang);
            let c = t.common();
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
                    let (mut doc, prev) = read_to_edit(lang)?;
                    doc.upsert(editing_id, schedule, command, comment, enabled)
                        .map_err(Error::InvalidArgument)?;
                    write_crontab(&doc, &prev)?;
                    build_snapshot(&doc, lang).close_sheet().toast(UiTone::Success, t.toast_saved())
                }
                "set_enabled" => {
                    let id = arg_task_id(&args);
                    let target = args["enabled"]
                        .as_bool()
                        .ok_or_else(|| Error::InvalidArgument("missing boolean 'enabled'".into()))?;
                    let (mut doc, prev) = read_to_edit(lang)?;
                    let (enabled, _) =
                        doc.set_enabled(id, target).map_err(Error::FailedPrecondition)?;
                    write_crontab(&doc, &prev)?;
                    build_snapshot(&doc, lang).toast(
                        UiTone::Success,
                        if enabled { c.enabled() } else { c.disabled() },
                    )
                }
                "toggle" => {
                    let id = arg_task_id(&args);
                    let (mut doc, prev) = read_to_edit(lang)?;
                    let (enabled, _) = doc.toggle(id).map_err(Error::FailedPrecondition)?;
                    write_crontab(&doc, &prev)?;
                    build_snapshot(&doc, lang).toast(
                        UiTone::Info,
                        if enabled { c.enabled() } else { c.disabled() },
                    )
                }
                "delete" => {
                    let id = arg_task_id(&args);
                    let (mut doc, prev) = read_to_edit(lang)?;
                    doc.delete(id).map_err(Error::FailedPrecondition)?;
                    write_crontab(&doc, &prev)?;
                    build_snapshot(&doc, lang).toast(UiTone::Warning, t.toast_deleted())
                }
                "run_now" => {
                    let id = arg_task_id(&args);
                    let doc = read_crontab()?;
                    let task = doc.find_task_lang(id, lang).map_err(Error::FailedPrecondition)?;
                    UiActionResult::new().run_job(
                        "runTask",
                        Some(json!({ "id": task.id })),
                        Some(t.job_title_cron(&task.summary)),
                    )
                }
                other => return Err(Error::InvalidArgument(format!("unknown action: {other}"))),
            };
            res.to_json().map_err(|e| Error::Internal(e.to_string()))
        }

        fn card() -> Result<String, Error> {
            let lang = current_lang();
            let t = L10n(lang);
            let c = t.common();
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
                    UiNode::stat(c.enabled())
                        .value(active.to_string())
                        .tone(UiTone::Success)
                        .build(),
                    UiNode::stat(c.total())
                        .value(tasks.len().to_string())
                        .tone(UiTone::Neutral)
                        .build(),
                ],
            )];
            if let Some(next) = soonest {
                children.push(
                    UiNode::banner(t.next_run())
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
