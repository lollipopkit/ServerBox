//! Standalone `serverbox.shares` plugin for ServerBox App & Monitor.
//!
//! Zero host crate dependencies (`sbm_parser` is NOT imported) and zero `regex`
//! dependency: SMB (Samba) & NFS probing, config rendering, atomic rollback
//! scripts, Samba password management, active connections, and reactive UI live
//! entirely inside this `wasm32-wasip2` plugin.

mod l10n;
pub mod model;

use l10n::L10n;
#[cfg(target_arch = "wasm32")]
use model::{
    EXIT_NOT_A_FOLDER, EXIT_REFUSED, NfsExport, ProbeOutcome, SmbShare, format_clients_for_input,
    parse_client_input,
};
use model::{Connections, Shares};
use sbm_plugin_sdk::{
    UiActionResult, UiActionSpec, UiConfirmSpec, UiDerived, UiDerivedOp, UiHeaderAction,
    UiItemMenuAction, UiNode, UiOption, UiSheetSpec, UiSpec, UiTone,
    i18n::Lang,
};
use serde_json::{Value, json};

fn patch_from(obj: Value) -> UiActionResult {
    UiActionResult::from_object(obj)
}

pub use sbm_plugin_sdk::text::truncate_utf8_unicode_ellipsis as truncate_utf8;

pub fn build_spec(lang: Lang) -> UiSpec {
    let t = L10n(lang);
    let c = t.common();

    let smb_tab = UiNode::column(
        10.0,
        vec![
            UiNode::cond("hasSmb")
                .equals(json!("missing"))
                .then(vec![
                    UiNode::empty_builder(t.smb_not_installed())
                        .subtitle(t.smb_not_installed_subtitle())
                        .icon("folder")
                        .action(
                            t.install(),
                            UiActionSpec::remote("install").with_arg("nfs", false),
                        )
                        .build(),
                ])
                .otherwise(vec![
                    UiNode::cond("hasSmb")
                        .equals(json!("ready"))
                        .then(vec![UiNode::row(
                            8.0,
                            vec![
                                UiNode::button("smb_add_btn", t.add_smb_share())
                                    .icon("add")
                                    .primary(true)
                                    .action(
                                        UiActionSpec::remote("open_smb_editor")
                                            .with_arg("isNew", true)
                                            .with_send_keys(["sharesJson"]),
                                    )
                                    .build(),
                                UiNode::button("smb_pw_btn", t.samba_password())
                                    .icon("key")
                                    .action(
                                        UiActionSpec::remote("open_smb_password")
                                            .with_send_keys(["sharesJson"]),
                                    )
                                    .build(),
                            ],
                        )])
                        .build(),
                    UiNode::search_bar("smb_search", "query", t.filter_smb_placeholder()),
                    UiNode::section_header_bound(t.smb_shares(), "filteredSmbCount"),
                    UiNode::item_list("smb_list", "filteredSmb", "name", "name")
                        .subtitle_field("subtitle")
                        .subtitle_monospace(true)
                        .badge_field("badge")
                        .tag_field("tag")
                        .meta_field("meta")
                        .row_action(
                            UiActionSpec::remote("open_smb_editor")
                                .with_arg("isNew", false)
                                .with_from_row("name", "name")
                                .with_send_keys(["sharesJson"]),
                        )
                        .menu_actions(vec![
                            UiItemMenuAction::new(
                                t.edit_inspect(),
                                UiActionSpec::remote("open_smb_editor")
                                    .with_arg("isNew", false)
                                    .with_from_row("name", "name")
                                    .with_send_keys(["sharesJson"]),
                            )
                            .icon("edit"),
                            UiItemMenuAction::new(
                                c.delete(),
                                UiActionSpec::remote("delete_smb")
                                    .with_from_row("name", "name")
                                    .with_confirm(
                                        UiConfirmSpec::new(
                                            t.delete_smb_confirm_title(),
                                            t.delete_smb_confirm_body(),
                                        )
                                        .confirm_label(c.delete())
                                        .destructive(true),
                                    ),
                            )
                            .icon("delete")
                            .destructive(true),
                        ])
                        .empty_text(t.no_smb_shares())
                        .empty_icon("folder")
                        .build(),
                ])
                .build(),
        ],
    );

    let nfs_tab = UiNode::column(
        10.0,
        vec![
            UiNode::cond("hasNfs")
                .equals(json!("missing"))
                .then(vec![
                    UiNode::empty_builder(t.nfs_not_installed())
                        .subtitle(t.nfs_not_installed_subtitle())
                        .icon("folder")
                        .action(
                            t.install(),
                            UiActionSpec::remote("install").with_arg("nfs", true),
                        )
                        .build(),
                ])
                .otherwise(vec![
                    UiNode::cond("hasNfs")
                        .equals(json!("ready"))
                        .then(vec![UiNode::row(
                            8.0,
                            vec![
                                UiNode::button("nfs_add_btn", t.add_nfs_export())
                                    .icon("add")
                                    .primary(true)
                                    .action(
                                        UiActionSpec::remote("open_nfs_editor")
                                            .with_arg("isNew", true)
                                            .with_send_keys(["sharesJson"]),
                                    )
                                    .build(),
                            ],
                        )])
                        .build(),
                    UiNode::search_bar("nfs_search", "query", t.filter_nfs_placeholder()),
                    UiNode::section_header_bound(t.nfs_exports(), "filteredNfsCount"),
                    UiNode::item_list("nfs_list", "filteredNfs", "path", "path")
                        .subtitle_field("subtitle")
                        .subtitle_monospace(true)
                        .badge_field("badge")
                        .tag_field("tag")
                        .meta_field("meta")
                        .row_action(
                            UiActionSpec::remote("open_nfs_editor")
                                .with_arg("isNew", false)
                                .with_from_row("path", "path")
                                .with_send_keys(["sharesJson"]),
                        )
                        .menu_actions(vec![
                            UiItemMenuAction::new(
                                t.edit_inspect(),
                                UiActionSpec::remote("open_nfs_editor")
                                    .with_arg("isNew", false)
                                    .with_from_row("path", "path")
                                    .with_send_keys(["sharesJson"]),
                            )
                            .icon("edit"),
                            UiItemMenuAction::new(
                                c.delete(),
                                UiActionSpec::remote("delete_nfs")
                                    .with_from_row("path", "path")
                                    .with_confirm(
                                        UiConfirmSpec::new(
                                            t.delete_nfs_confirm_title(),
                                            t.delete_nfs_confirm_body(),
                                        )
                                        .confirm_label(c.delete())
                                        .destructive(true),
                                    ),
                            )
                            .icon("delete")
                            .destructive(true),
                        ])
                        .empty_text(t.no_nfs_exports())
                        .empty_icon("folder")
                        .build(),
                ])
                .build(),
        ],
    );

    let connections_tab = UiNode::column(
        10.0,
        vec![
            UiNode::row(
                8.0,
                vec![
                    UiNode::button("load_conn_btn", t.refresh_connections_root())
                        .icon("refresh")
                        .action(UiActionSpec::remote("load_connections"))
                        .build(),
                ],
            ),
            UiNode::section_header_bound(t.smb_sessions(), "smbConnCount"),
            UiNode::item_list("smb_conn_list", "smbConnections", "key", "share")
                .subtitle_field("subtitle")
                .subtitle_monospace(true)
                .badge_field("user")
                .meta_field("since")
                .empty_text(t.no_smb_sessions())
                .empty_icon("folder")
                .build(),
            UiNode::section_header_bound(t.nfs_clients(), "nfsConnCount"),
            UiNode::item_list("nfs_conn_list", "nfsConnections", "host", "host")
                .subtitle_monospace(true)
                .badge_field("badge")
                .empty_text(t.no_nfs_clients())
                .empty_icon("network")
                .build(),
        ],
    );

    let root = UiNode::column(
        12.0,
        vec![
            UiNode::grid(
                3,
                8.0,
                vec![
                    UiNode::stat("SMB")
                        .value_key("smbCountText")
                        .delta_key("smbStatusText")
                        .build(),
                    UiNode::stat("NFS")
                        .value_key("nfsCountText")
                        .delta_key("nfsStatusText")
                        .build(),
                    UiNode::stat(t.connections())
                        .value_key("connCountText")
                        .delta_key("connDeltaText")
                        .build(),
                ],
            ),
            UiNode::cond("unsupportedText")
                .truthy(true)
                .then(vec![
                    UiNode::empty_builder(c.unavailable())
                        .subtitle_key("unsupportedText")
                        .icon("folder")
                        .build(),
                ])
                .otherwise(vec![
                    UiNode::tabs(
                        "shares_tabs",
                        vec![
                            UiOption::new("smb", "SMB"),
                            UiOption::new("nfs", "NFS"),
                            UiOption::new("connections", t.connections()),
                        ],
                    )
                    .selected("smb")
                    .bind("tab")
                    .build(),
                    UiNode::cond("tab")
                        .equals(json!("smb"))
                        .then(vec![smb_tab])
                        .build(),
                    UiNode::cond("tab")
                        .equals(json!("nfs"))
                        .then(vec![nfs_tab])
                        .build(),
                    UiNode::cond("tab")
                        .equals(json!("connections"))
                        .then(vec![connections_tab])
                        .build(),
                ])
                .build(),
        ],
    );

    let smb_editor_sheet = UiSheetSpec::new(
        "{{editorTitle}}",
        UiNode::column(
            10.0,
            vec![
                UiNode::cond("editorReadOnly")
                    .truthy(true)
                    .then(vec![
                        UiNode::banner(t.external_banner())
                            .icon("info")
                            .title(t.smb_external_readonly_notice())
                            .tone(UiTone::Neutral)
                            .build(),
                    ])
                    .build(),
                UiNode::input("smb_name_in")
                    .label(t.share_name())
                    .placeholder(t.share_name_placeholder())
                    .bind("smbName")
                    .build(),
                UiNode::input("smb_path_in")
                    .label(t.folder_path())
                    .placeholder("/mnt/data")
                    .bind("smbPath")
                    .build(),
                UiNode::cond("foldersHint")
                    .truthy(true)
                    .then(vec![
                        UiNode::text_bound("foldersHint")
                            .style("caption")
                            .monospace(true)
                            .build(),
                    ])
                    .build(),
                UiNode::input("smb_comment_in")
                    .label(t.description_optional())
                    .placeholder(t.short_description())
                    .bind("smbComment")
                    .build(),
                UiNode::switch("smb_ro_sw", t.read_only())
                    .bind("smbReadOnly")
                    .build(),
                UiNode::switch("smb_guest_sw", t.allow_guest_access())
                    .bind("smbGuest")
                    .build(),
                UiNode::input("smb_users_in")
                    .label(t.allowed_users_label())
                    .placeholder(t.allowed_users_placeholder())
                    .bind("smbUsers")
                    .build(),
                UiNode::cond("accountsHint")
                    .truthy(true)
                    .then(vec![
                        UiNode::text_bound("accountsHint")
                            .style("caption")
                            .monospace(true)
                            .build(),
                    ])
                    .build(),
                UiNode::switch("smb_tm_sw", "Time Machine (macOS)")
                    .subtitle(t.time_machine_subtitle())
                    .bind("smbTimeMachine")
                    .build(),
                UiNode::switch("smb_recycle_sw", t.recycle_bin())
                    .subtitle(t.recycle_bin_subtitle())
                    .bind("smbRecycle")
                    .build(),
            ],
        ),
    )
    .submit(
        t.save_smb_share(),
        UiActionSpec::remote("save_smb").with_send_keys([
            "editorReadOnly",
            "editorOriginalKey",
            "smbName",
            "smbPath",
            "smbComment",
            "smbReadOnly",
            "smbGuest",
            "smbUsers",
            "smbTimeMachine",
            "smbRecycle",
            "sharesJson",
        ]),
    );

    let nfs_editor_sheet = UiSheetSpec::new(
        "{{editorTitle}}",
        UiNode::column(
            10.0,
            vec![
                UiNode::cond("editorReadOnly")
                    .truthy(true)
                    .then(vec![
                        UiNode::banner(t.external_banner())
                            .icon("info")
                            .title(t.nfs_external_readonly_notice())
                            .tone(UiTone::Neutral)
                            .build(),
                    ])
                    .build(),
                UiNode::input("nfs_path_in")
                    .label(t.export_folder_path())
                    .placeholder("/mnt/data")
                    .bind("nfsPath")
                    .build(),
                UiNode::cond("foldersHint")
                    .truthy(true)
                    .then(vec![
                        UiNode::text_bound("foldersHint")
                            .style("caption")
                            .monospace(true)
                            .build(),
                    ])
                    .build(),
                UiNode::input("nfs_clients_in")
                    .label(t.nfs_clients_label())
                    .placeholder("192.168.1.0/24(rw,root) *(ro,all)")
                    .bind("nfsClients")
                    .build(),
                UiNode::switch("nfs_ro_sw", t.nfs_default_ro())
                    .bind("nfsDefaultRo")
                    .build(),
                UiNode::select(
                    "nfs_squash_sel",
                    vec![
                        UiOption::new("root", t.nfs_root_squash_default()),
                        UiOption::new("all", "all_squash"),
                        UiOption::new("none", "no_root_squash"),
                    ],
                )
                .label(t.nfs_default_squash())
                .value("root")
                .bind("nfsDefaultSquash")
                .build(),
            ],
        ),
    )
    .submit(
        t.save_nfs_export(),
        UiActionSpec::remote("save_nfs").with_send_keys([
            "editorReadOnly",
            "editorOriginalKey",
            "nfsPath",
            "nfsClients",
            "nfsDefaultRo",
            "nfsDefaultSquash",
            "sharesJson",
        ]),
    );

    let smb_password_sheet = UiSheetSpec::new(
        t.set_samba_password_title(),
        UiNode::column(
            10.0,
            vec![
                UiNode::input("pw_user_in")
                    .label(t.linux_account())
                    .placeholder(t.linux_account_placeholder())
                    .bind("pwUser")
                    .build(),
                UiNode::cond("accountsHint")
                    .truthy(true)
                    .then(vec![
                        UiNode::text_bound("accountsHint")
                            .style("caption")
                            .monospace(true)
                            .build(),
                    ])
                    .build(),
                UiNode::input("pw_pass_in")
                    .label(t.new_samba_password())
                    .placeholder(t.enter_password())
                    .bind("pwPass")
                    .obscure(true)
                    .build(),
                UiNode::input("pw_confirm_in")
                    .label(t.confirm_password())
                    .placeholder(t.reenter_password())
                    .bind("pwConfirm")
                    .obscure(true)
                    .build(),
            ],
        ),
    )
    .submit(
        t.set_password(),
        UiActionSpec::remote("set_smb_password").with_send_keys([
            "pwUser",
            "pwPass",
            "pwConfirm",
        ]),
    );

    UiSpec::new(root)
        .state("tab", json!("smb"))
        .state("query", json!(""))
        .state("unsupportedText", json!(""))
        .state("hasSmb", json!("loading"))
        .state("hasNfs", json!("loading"))
        .state("smbCountText", json!("0"))
        .state("smbStatusText", json!(""))
        .state("nfsCountText", json!("0"))
        .state("nfsStatusText", json!(""))
        .state("connCountText", json!("—"))
        .state("connDeltaText", json!(t.tap_to_inspect()))
        .state("sharesJson", json!(""))
        .state("smbShares", json!([]))
        .state("nfsExports", json!([]))
        .state("smbConnections", json!([]))
        .state("nfsConnections", json!([]))
        .state("foldersHint", json!(""))
        .state("accountsHint", json!(""))
        .state("editorTitle", json!(""))
        .state("editorReadOnly", json!(false))
        .state("editorOriginalKey", json!(""))
        .state("smbName", json!(""))
        .state("smbPath", json!(""))
        .state("smbComment", json!(""))
        .state("smbReadOnly", json!(false))
        .state("smbGuest", json!(false))
        .state("smbUsers", json!(""))
        .state("smbTimeMachine", json!(false))
        .state("smbRecycle", json!(false))
        .state("nfsPath", json!(""))
        .state("nfsClients", json!(""))
        .state("nfsDefaultRo", json!(false))
        .state("nfsDefaultSquash", json!("root"))
        .state("pwUser", json!(""))
        .state("pwPass", json!(""))
        .state("pwConfirm", json!(""))
        .derived(
            UiDerived::new("filteredSmb", "smbShares")
                .op(UiDerivedOp::search("query", ["name", "subtitle", "tag"])),
        )
        .derived(UiDerived::new("filteredSmbCount", "filteredSmb").op(UiDerivedOp::count()))
        .derived(
            UiDerived::new("filteredNfs", "nfsExports")
                .op(UiDerivedOp::search("query", ["path", "subtitle"])),
        )
        .derived(UiDerived::new("filteredNfsCount", "filteredNfs").op(UiDerivedOp::count()))
        .derived(UiDerived::new("smbConnCount", "smbConnections").op(UiDerivedOp::count()))
        .derived(UiDerived::new("nfsConnCount", "nfsConnections").op(UiDerivedOp::count()))
        .sheet("smb_editor", smb_editor_sheet)
        .sheet("nfs_editor", nfs_editor_sheet)
        .sheet("smb_password", smb_password_sheet)
        .header_action(UiHeaderAction::new(
            "refresh",
            c.refresh(),
            "refresh",
            UiActionSpec::remote("load"),
        ))
        .init_action("load")
        .refresh_action("load")
}

pub fn build_shares_patch(shares: &Shares, lang: Lang) -> UiActionResult {
    let t = L10n(lang);
    let c = t.common();

    let smb_rows: Vec<Value> = shares
        .smb
        .iter()
        .map(|s| {
            let mut flags = Vec::new();
            flags.push(if s.read_only { "RO" } else { "RW" });
            if s.guest {
                flags.push(t.flag_guest());
            }
            if s.time_machine {
                flags.push("Time Machine");
            }
            if s.recycle {
                flags.push(t.flag_recycle());
            }
            let meta = if s.users.is_empty() {
                flags.join(" · ")
            } else {
                t.smb_meta_users(flags.join(" · "), s.users.join(", "))
            };
            let subtitle = match &s.comment {
                Some(c) => format!("{} — {c}", s.path),
                None => s.path.clone(),
            };
            json!({
                "name": s.name,
                "subtitle": subtitle,
                "badge": if s.managed {
                    t.badge_managed()
                } else {
                    t.badge_external()
                },
                "tag": if s.read_only { "RO" } else { "RW" },
                "meta": meta,
            })
        })
        .collect();

    let nfs_rows: Vec<Value> = shares
        .nfs
        .iter()
        .map(|e| {
            let summary = e
                .clients
                .iter()
                .map(|c| {
                    format!(
                        "{}({},{})",
                        c.host,
                        if c.read_only { "ro" } else { "rw" },
                        c.squash
                    )
                })
                .collect::<Vec<_>>()
                .join(" ");
            let client_count = e.clients.len();
            let client_tag = match client_count {
                1 => t.nfs_one_client().to_string(),
                n => t.nfs_clients_count(n),
            };
            json!({
                "path": e.path,
                "subtitle": summary,
                "badge": if e.managed {
                    t.badge_managed()
                } else {
                    t.badge_external()
                },
                "tag": client_tag,
                "meta": "",
            })
        })
        .collect();

    let folders_hint = if shares.folders.is_empty() {
        String::new()
    } else {
        t.mounted_folders_hint(shares.folders.join(", "))
    };
    let accounts_hint = if shares.accounts.is_empty() {
        String::new()
    } else {
        t.accounts_hint(shares.accounts.join(", "))
    };
    let shares_json = serde_json::to_string(shares).unwrap_or_default();

    let has_smb_tool = shares.has_tool("smbd") || shares.has_tool("testparm");
    let has_nfs_tool = shares.has_tool("exportfs");
    let smb_mode = if has_smb_tool {
        "ready"
    } else if shares.smb.is_empty() {
        "missing"
    } else {
        "readonly"
    };
    let nfs_mode = if has_nfs_tool {
        "ready"
    } else if shares.nfs.is_empty() {
        "missing"
    } else {
        "readonly"
    };

    patch_from(json!({
        "unsupportedText": "",
        "hasSmb": smb_mode,
        "hasNfs": nfs_mode,
        "smbCountText": shares.smb.len().to_string(),
        "smbStatusText": if shares.smb_active { c.running() } else { c.stopped() },
        "nfsCountText": shares.nfs.len().to_string(),
        "nfsStatusText": if shares.nfs_active { c.running() } else { c.stopped() },
        "sharesJson": shares_json,
        "smbShares": smb_rows,
        "nfsExports": nfs_rows,
        "foldersHint": folders_hint,
        "accountsHint": accounts_hint,
    }))
}

pub fn build_connections_patch(conn: &Connections, lang: Lang) -> UiActionResult {
    let guest_label = L10n(lang).conn_guest();
    let smb_rows: Vec<Value> = conn
        .smb
        .iter()
        .enumerate()
        .map(|(i, c)| {
            json!({
                "key": format!("{i}-{}-{}", c.share, c.machine),
                "share": c.share,
                "subtitle": c.machine,
                "user": c.user.clone().unwrap_or_else(|| guest_label.into()),
                "since": c.since.clone().unwrap_or_default(),
            })
        })
        .collect();
    let nfs_rows: Vec<Value> = conn
        .nfs
        .iter()
        .map(|h| json!({ "host": h, "badge": "NFS" }))
        .collect();
    let total = conn.smb.len() + conn.nfs.len();
    patch_from(json!({
        "connCountText": total.to_string(),
        "connDeltaText": format!("{} SMB · {} NFS", conn.smb.len(), conn.nfs.len()),
        "smbConnections": smb_rows,
        "nfsConnections": nfs_rows,
    }))
}

#[cfg(target_arch = "wasm32")]
fn str_field<'a>(payload: &'a Value, key: &str) -> &'a str {
    payload.get(key).and_then(Value::as_str).unwrap_or("")
}

#[cfg(target_arch = "wasm32")]
fn bool_field(payload: &Value, key: &str) -> bool {
    payload.get(key).and_then(Value::as_bool).unwrap_or(false)
}

#[cfg(target_arch = "wasm32")]
fn parse_cached_shares(payload: &Value) -> Shares {
    serde_json::from_str::<Shares>(str_field(payload, "sharesJson")).unwrap_or_default()
}

#[cfg(target_arch = "wasm32")]
mod wasm_entry {
    use super::*;

    wit_bindgen::generate!({
        world: "serverbox:shares/shares@0.1.0",
        path: ["../../crates/sbm_app_runtime/wit", "wit"],
        generate_all,
    });

    use exports::serverbox::shares::{api, jobs};
    use exports::sbm::app::ui;
    use sbm::app::{job, root, shell, types::Error};

    struct SharesPlugin;

    struct CmdOut {
        stdout: String,
        stderr: String,
        code: i32,
    }

    fn exec_shell(cmd: &str) -> Result<CmdOut, Error> {
        let out = shell::exec(cmd, None)?;
        Ok(CmdOut {
            stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
            stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
            code: out.status,
        })
    }

    fn exec_root_shell(cmd: &str) -> Result<CmdOut, Error> {
        let out = root::exec(cmd)?;
        Ok(CmdOut {
            stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
            stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
            code: out.status,
        })
    }

    fn exec_root_shell_stdin(cmd: &str, stdin: &mut String) -> Result<CmdOut, Error> {
        let mut buf = stdin.as_bytes().to_vec();
        sbm_plugin_sdk::secret::wipe_string(stdin);
        let res = root::exec_stdin(cmd, &buf);
        sbm_plugin_sdk::secret::wipe_bytes(&mut buf);
        let out = res?;
        Ok(CmdOut {
            stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
            stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
            code: out.status,
        })
    }

    fn is_monitor_sudo_error(err: &Error) -> bool {
        matches!(err, Error::PermissionDenied(m) if sbm_plugin_sdk::is_monitor_sudo_denied(m))
    }

    fn probe_live() -> Result<ProbeOutcome, Error> {
        let out = exec_shell(model::READ_COMMAND)?;
        Ok(model::parse_probe(&out.stdout))
    }

    fn load_full_ui(lang: Lang) -> Result<UiActionResult, Error> {
        match probe_live()? {
            ProbeOutcome::UnsupportedOs(os) => Ok(patch_from(json!({
                "unsupportedText": L10n(lang).unsupported_os(os),
                "smbShares": [],
                "nfsExports": [],
            }))),
            ProbeOutcome::Ready(shares) => Ok(build_shares_patch(&shares, lang)),
        }
    }

    fn run_write_script(
        script: &str,
        ok_msg: &str,
        close_sheet: bool,
        lang: Lang,
    ) -> Result<UiActionResult, Error> {
        run_write_script_with_stdin(script, None, ok_msg, close_sheet, lang)
    }

    fn run_write_script_with_stdin(
        script: &str,
        mut stdin: Option<&mut String>,
        ok_msg: &str,
        close_sheet: bool,
        lang: Lang,
    ) -> Result<UiActionResult, Error> {
        let t = L10n(lang);
        let out = match stdin.take() {
            Some(s) => exec_root_shell_stdin(script, s),
            None => exec_root_shell(script),
        };
        let out = match out {
            Ok(o) => o,
            Err(err) if is_monitor_sudo_error(&err) => return Err(err),
            Err(err) => {
                return Ok(UiActionResult::new().toast(
                    UiTone::Danger,
                    truncate_utf8(&t.operation_failed(format!("{err:?}")), 512),
                ));
            }
        };
        if out.code != 0 {
            let msg = if out.code == EXIT_NOT_A_FOLDER {
                t.folder_not_found(out.stderr.trim())
            } else if out.code == EXIT_REFUSED {
                t.config_refused_restored().into()
            } else if !out.stderr.trim().is_empty() {
                out.stderr.trim().to_string()
            } else {
                t.command_exited_code(out.code)
            };
            return Ok(UiActionResult::new().toast(UiTone::Danger, truncate_utf8(&msg, 512)));
        }
        let mut res = load_full_ui(lang)?;
        if close_sheet {
            res = res.close_sheet();
        }
        Ok(res.toast(UiTone::Success, ok_msg))
    }

    impl api::Guest for SharesPlugin {
        fn get_shares() -> Result<String, Error> {
            match probe_live()? {
                ProbeOutcome::Ready(shares) => {
                    serde_json::to_string(&shares).map_err(|e| Error::Internal(e.to_string()))
                }
                ProbeOutcome::UnsupportedOs(os) => {
                    Err(Error::Unavailable(format!("shares require Linux (detected: {os})")))
                }
            }
        }

        fn get_connections() -> Result<String, Error> {
            let out = exec_root_shell(model::CONNECTIONS_COMMAND)?;
            let conn = model::parse_connections(&out.stdout);
            serde_json::to_string(&conn).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    impl jobs::Guest for SharesPlugin {
        fn install_samba() -> Result<i32, Error> {
            let lang = Lang::from_tag(&sbm::app::host::locale());
            job::line(L10n(lang).installing_samba());
            job::run_root(&model::install_script(false))
        }

        fn install_nfs() -> Result<i32, Error> {
            let lang = Lang::from_tag(&sbm::app::host::locale());
            job::line(L10n(lang).installing_nfs());
            job::run_root(&model::install_script(true))
        }
    }

    impl ui::Guest for SharesPlugin {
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
                "load" => load_full_ui(lang)?,
                "install" => {
                    let nfs = bool_field(&payload, "nfs");
                    let (method, title) = if nfs {
                        ("installNfs", t.install_nfs_title())
                    } else {
                        ("installSamba", t.install_samba_title())
                    };
                    UiActionResult::new().run_job(method, None, Some(title.into()))
                }
                "load_connections" => {
                    let out = match exec_root_shell(model::CONNECTIONS_COMMAND) {
                        Ok(o) => o,
                        Err(err) if is_monitor_sudo_error(&err) => return Err(err),
                        Err(err) => {
                            return UiActionResult::new()
                                .toast(
                                    UiTone::Warning,
                                    truncate_utf8(
                                        &t.connections_unavailable(format!("{err:?}")),
                                        512,
                                    ),
                                )
                                .to_json()
                                .map_err(|e| Error::Internal(e.to_string()));
                        }
                    };
                    let conn = model::parse_connections(&out.stdout);
                    build_connections_patch(&conn, lang)
                        .toast(UiTone::Success, t.connections_updated())
                }
                "open_smb_editor" => {
                    let is_new = bool_field(&payload, "isNew");
                    let shares = parse_cached_shares(&payload);
                    if is_new {
                        let default_path = shares.folders.first().cloned().unwrap_or_default();
                        patch_from(json!({
                            "editorTitle": t.new_smb_share(),
                            "editorReadOnly": false,
                            "editorOriginalKey": "",
                            "smbName": "",
                            "smbPath": default_path,
                            "smbComment": "",
                            "smbReadOnly": false,
                            "smbGuest": false,
                            "smbUsers": "",
                            "smbTimeMachine": false,
                            "smbRecycle": false,
                        }))
                        .open_sheet("smb_editor")
                    } else {
                        let name = str_field(&payload, "name");
                        let Some(s) = shares.smb.iter().find(|x| x.name == name) else {
                            return UiActionResult::new()
                                .toast(UiTone::Warning, t.smb_share_not_found(name))
                                .to_json()
                                .map_err(|e| Error::Internal(e.to_string()));
                        };
                        patch_from(json!({
                            "editorTitle": format!("SMB · {}", s.name),
                            "editorReadOnly": !s.managed,
                            "editorOriginalKey": s.name,
                            "smbName": s.name,
                            "smbPath": s.path,
                            "smbComment": s.comment.clone().unwrap_or_default(),
                            "smbReadOnly": s.read_only,
                            "smbGuest": s.guest,
                            "smbUsers": s.users.join(" "),
                            "smbTimeMachine": s.time_machine,
                            "smbRecycle": s.recycle,
                        }))
                        .open_sheet("smb_editor")
                    }
                }
                "save_smb" => {
                    if bool_field(&payload, "editorReadOnly") {
                        return UiActionResult::new()
                            .toast(UiTone::Warning, t.smb_external_readonly_err())
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    }
                    let shares = match probe_live()? {
                        ProbeOutcome::Ready(s) => s,
                        ProbeOutcome::UnsupportedOs(os) => {
                            return UiActionResult::new()
                                .toast(UiTone::Danger, t.shares_require_linux(os))
                                .to_json()
                                .map_err(|e| Error::Internal(e.to_string()));
                        }
                    };
                    if shares.smb_parse_failed {
                        return UiActionResult::new()
                            .toast(UiTone::Danger, t.testparm_failed())
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    }
                    let orig = str_field(&payload, "editorOriginalKey");
                    let name = str_field(&payload, "smbName").trim().to_string();
                    if shares
                        .smb
                        .iter()
                        .any(|s| !s.managed && s.name.eq_ignore_ascii_case(&name))
                    {
                        return UiActionResult::new()
                            .toast(UiTone::Danger, t.smb_name_conflict(name))
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    }
                    let comment = str_field(&payload, "smbComment").trim();
                    let users: Vec<String> = str_field(&payload, "smbUsers")
                        .split([',', ' '])
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(String::from)
                        .collect();
                    let next_item = SmbShare {
                        name,
                        path: str_field(&payload, "smbPath").trim().to_string(),
                        comment: (!comment.is_empty()).then(|| comment.to_string()),
                        read_only: bool_field(&payload, "smbReadOnly"),
                        guest: bool_field(&payload, "smbGuest"),
                        users,
                        time_machine: bool_field(&payload, "smbTimeMachine"),
                        recycle: bool_field(&payload, "smbRecycle"),
                        managed: true,
                    };
                    let mut managed: Vec<SmbShare> = shares
                        .smb
                        .into_iter()
                        .filter(|s| s.managed && (orig.is_empty() || !s.name.eq_ignore_ascii_case(orig)))
                        .collect();
                    managed.push(next_item);
                    match model::smb_script(&managed) {
                        Ok(script) => {
                            run_write_script(&script, t.smb_shares_saved(), true, lang)?
                        }
                        Err(e) => UiActionResult::new()
                            .toast(UiTone::Danger, e.localized_message(lang)),
                    }
                }
                "delete_smb" => {
                    let name = str_field(&payload, "name");
                    let shares = match probe_live()? {
                        ProbeOutcome::Ready(s) => s,
                        ProbeOutcome::UnsupportedOs(os) => {
                            return UiActionResult::new()
                                .toast(UiTone::Danger, t.shares_require_linux(os))
                                .to_json()
                                .map_err(|e| Error::Internal(e.to_string()));
                        }
                    };
                    if shares.smb_parse_failed {
                        return UiActionResult::new()
                            .toast(UiTone::Danger, t.testparm_failed())
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    }
                    if !shares.smb.iter().any(|s| s.managed && s.name.eq_ignore_ascii_case(name)) {
                        return UiActionResult::new()
                            .toast(UiTone::Warning, t.smb_only_managed_deletable())
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    }
                    let remaining: Vec<SmbShare> = shares
                        .smb
                        .into_iter()
                        .filter(|s| s.managed && !s.name.eq_ignore_ascii_case(name))
                        .collect();
                    match model::smb_script(&remaining) {
                        Ok(script) => {
                            let ok = t.smb_share_deleted(name);
                            run_write_script(&script, &ok, false, lang)?
                        }
                        Err(e) => UiActionResult::new()
                            .toast(UiTone::Danger, e.localized_message(lang)),
                    }
                }
                "open_nfs_editor" => {
                    let is_new = bool_field(&payload, "isNew");
                    let shares = parse_cached_shares(&payload);
                    if is_new {
                        let default_path = shares.folders.first().cloned().unwrap_or_default();
                        patch_from(json!({
                            "editorTitle": t.new_nfs_export(),
                            "editorReadOnly": false,
                            "editorOriginalKey": "",
                            "nfsPath": default_path,
                            "nfsClients": "*",
                            "nfsDefaultRo": false,
                            "nfsDefaultSquash": "root",
                        }))
                        .open_sheet("nfs_editor")
                    } else {
                        let path = str_field(&payload, "path");
                        let Some(e) = shares.nfs.iter().find(|x| x.path == path) else {
                            return UiActionResult::new()
                                .toast(UiTone::Warning, t.nfs_export_not_found(path))
                                .to_json()
                                .map_err(|e| Error::Internal(e.to_string()));
                        };
                        patch_from(json!({
                            "editorTitle": format!("NFS · {}", e.path),
                            "editorReadOnly": !e.managed,
                            "editorOriginalKey": e.path,
                            "nfsPath": e.path,
                            "nfsClients": format_clients_for_input(&e.clients),
                            "nfsDefaultRo": e.clients.first().is_some_and(|c| c.read_only),
                            "nfsDefaultSquash": e.clients.first().map(|c| c.squash.as_str()).unwrap_or("root"),
                        }))
                        .open_sheet("nfs_editor")
                    }
                }
                "save_nfs" => {
                    if bool_field(&payload, "editorReadOnly") {
                        return UiActionResult::new()
                            .toast(UiTone::Warning, t.nfs_external_readonly_err())
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    }
                    let shares = match probe_live()? {
                        ProbeOutcome::Ready(s) => s,
                        ProbeOutcome::UnsupportedOs(os) => {
                            return UiActionResult::new()
                                .toast(UiTone::Danger, t.shares_require_linux(os))
                                .to_json()
                                .map_err(|e| Error::Internal(e.to_string()));
                        }
                    };
                    let orig = str_field(&payload, "editorOriginalKey");
                    let clients = parse_client_input(
                        str_field(&payload, "nfsClients"),
                        bool_field(&payload, "nfsDefaultRo"),
                        str_field(&payload, "nfsDefaultSquash"),
                    );
                    let next_item = NfsExport {
                        path: str_field(&payload, "nfsPath").trim().to_string(),
                        clients,
                        managed: true,
                    };
                    let mut managed: Vec<NfsExport> = shares
                        .nfs
                        .into_iter()
                        .filter(|e| e.managed && (orig.is_empty() || e.path != orig))
                        .collect();
                    managed.push(next_item);
                    match model::nfs_script(&managed) {
                        Ok(script) => {
                            run_write_script(&script, t.nfs_exports_saved(), true, lang)?
                        }
                        Err(e) => UiActionResult::new()
                            .toast(UiTone::Danger, e.localized_message(lang)),
                    }
                }
                "delete_nfs" => {
                    let path = str_field(&payload, "path");
                    let shares = match probe_live()? {
                        ProbeOutcome::Ready(s) => s,
                        ProbeOutcome::UnsupportedOs(os) => {
                            return UiActionResult::new()
                                .toast(UiTone::Danger, t.shares_require_linux(os))
                                .to_json()
                                .map_err(|e| Error::Internal(e.to_string()));
                        }
                    };
                    if !shares.nfs.iter().any(|e| e.managed && e.path == path) {
                        return UiActionResult::new()
                            .toast(UiTone::Warning, t.nfs_only_managed_deletable())
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    }
                    let remaining: Vec<NfsExport> = shares
                        .nfs
                        .into_iter()
                        .filter(|e| e.managed && e.path != path)
                        .collect();
                    match model::nfs_script(&remaining) {
                        Ok(script) => {
                            let ok = t.nfs_export_deleted(path);
                            run_write_script(&script, &ok, false, lang)?
                        }
                        Err(e) => UiActionResult::new()
                            .toast(UiTone::Danger, e.localized_message(lang)),
                    }
                }
                "open_smb_password" => {
                    let shares = parse_cached_shares(&payload);
                    let default_user = shares.accounts.first().cloned().unwrap_or_default();
                    patch_from(json!({
                        "pwUser": default_user,
                        "pwPass": "",
                        "pwConfirm": "",
                    }))
                    .open_sheet("smb_password")
                }
                "set_smb_password" => {
                    let user = str_field(&payload, "pwUser").trim();
                    let p1 = str_field(&payload, "pwPass");
                    let p2 = str_field(&payload, "pwConfirm");
                    if p1 != p2 {
                        return patch_from(json!({ "pwPass": "", "pwConfirm": "" }))
                            .toast(UiTone::Danger, t.passwords_mismatch())
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    }
                    match model::smb_password_script(user) {
                        Ok(script) => match model::smb_password_stdin(p1) {
                            Ok(mut stdin_payload) => {
                                let ok = t.samba_password_updated(user);
                                let mut res = run_write_script_with_stdin(
                                    &script,
                                    Some(&mut stdin_payload),
                                    &ok,
                                    true,
                                    lang,
                                )?;
                                res.patch.insert("pwPass".into(), json!(""));
                                res.patch.insert("pwConfirm".into(), json!(""));
                                res
                            }
                            Err(e) => patch_from(json!({ "pwPass": "", "pwConfirm": "" }))
                                .toast(UiTone::Danger, e.localized_message(lang)),
                        },
                        Err(e) => patch_from(json!({ "pwPass": "", "pwConfirm": "" }))
                            .toast(UiTone::Danger, e.localized_message(lang)),
                    }
                }
                _ => UiActionResult::new().toast(UiTone::Warning, t.unknown_action(&action_id)),
            };
            result
                .to_json()
                .map_err(|e| Error::Internal(e.to_string()))
        }

        fn card() -> Result<String, Error> {
            let lang = Lang::from_tag(&sbm::app::host::locale());
            let t = L10n(lang);
            let node = match probe_live()? {
                ProbeOutcome::Ready(s)
                    if !s.smb.is_empty() || !s.nfs.is_empty() || s.smb_active || s.nfs_active =>
                {
                    let on = t.card_active();
                    let off = t.card_off();
                    UiNode::row(
                        8.0,
                        vec![
                            UiNode::badge(format!("{} SMB · {} NFS", s.smb.len(), s.nfs.len()))
                                .icon("folder")
                                .tone(if s.smb_active || s.nfs_active {
                                    UiTone::Success
                                } else {
                                    UiTone::Neutral
                                })
                                .build(),
                            UiNode::text(format!(
                                "SMB {} · NFS {}",
                                if s.smb_active { on } else { off },
                                if s.nfs_active { on } else { off }
                            ))
                            .style("caption")
                            .build(),
                        ],
                    )
                }
                ProbeOutcome::Ready(_) | ProbeOutcome::UnsupportedOs(_) => UiNode::hidden(),
            };
            serde_json::to_string(&node).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    export!(SharesPlugin);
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
        assert!(build_spec(Lang::Zh).to_json().unwrap().contains("SMB 共享"));
        assert!(build_spec(Lang::ZhTw).to_json().unwrap().contains("SMB 共用"));
        assert!(build_spec(Lang::Ja).to_json().unwrap().contains("SMB 共有"));
        assert!(build_spec(Lang::De).to_json().unwrap().contains("SMB-Freigaben"));
        assert_eq!(
            model::ShareError::InvalidUser.localized_message(Lang::Zh),
            "无效的 Linux 用户名"
        );
        assert_eq!(
            model::ShareError::InvalidUser.localized_message(Lang::De),
            "Ungültiger Linux-Benutzername"
        );
    }
}
