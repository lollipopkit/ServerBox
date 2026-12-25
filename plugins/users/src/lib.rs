//! Standalone `serverbox.users` plugin for ServerBox App & Monitor.
//!
//! Zero host crate dependencies (`sbm_parser` is NOT imported): Linux passwd,
//! group, shadow, authorized_keys, and sudoers parsing plus useradd/usermod/
//! userdel/groupadd/gpasswd/groupdel command building live entirely inside this
//! `wasm32-wasip2` plugin.

pub mod model;

use sbm_plugin_sdk::{
    UiActionSpec, UiConfirmSpec, UiDerived, UiDerivedOp, UiFabSpec, UiHeaderAction,
    UiItemMenuAction, UiNode, UiOption, UiPageSpec, UiSheetSpec, UiSpec, UiTone,
    i18n::{Lang, pick_zh_tw},
};
use serde_json::json;

fn open_user_editor_from_row() -> UiActionSpec {
    UiActionSpec::open_sheet("user_editor")
        .with_set("fromDetail", false)
        .with_set("draftUserIsEdit", true)
        .with_set("draftUserPassword", "")
        .with_set("draftUserMoveHome", false)
        .with_set("draftUserCreateHome", true)
        .with_set("draftUserSystem", false)
        .with_from_row("draftUserName", "name")
        .with_from_row("draftUserComment", "comment")
        .with_from_row("draftUserHome", "home")
        .with_from_row("draftUserShell", "shell")
        .with_from_row("draftUserPrimaryGroup", "primaryGroup")
        .with_from_row("draftUserExtraGroups", "extraGroupsCsv")
        .with_from_row("origUserComment", "comment")
        .with_from_row("origUserHome", "home")
        .with_from_row("origUserShell", "shell")
        .with_from_row("origUserPrimaryGroup", "primaryGroup")
        .with_from_row("origUserExtraGroups", "extraGroupsCsv")
}

fn open_user_delete_from_row() -> UiActionSpec {
    UiActionSpec::open_sheet("delete_user")
        .with_set("fromDetail", false)
        .with_set("deleteUserRemoveHome", false)
        .with_from_row("deleteUserName", "name")
}

fn user_menu_actions(lang: Lang) -> Vec<UiItemMenuAction> {
    vec![
        UiItemMenuAction::new(
            pick_zh_tw(lang, "Details", "详情", "詳情"),
            UiActionSpec::remote("inspect_user").with_from_row("name", "name"),
        )
        .icon("visibility"),
        UiItemMenuAction::new(
            pick_zh_tw(lang, "Edit", "编辑", "編輯"),
            open_user_editor_from_row(),
        )
        .icon("edit"),
        UiItemMenuAction::new(
            pick_zh_tw(lang, "Delete", "删除", "刪除"),
            open_user_delete_from_row(),
        )
        .icon("delete")
        .destructive(true),
    ]
}

fn build_user_list(id: &str, items_key: &str, lang: Lang) -> UiNode {
    UiNode::item_list(id, items_key, "name", "name")
        .subtitle_field("subtitle")
        .subtitle_monospace(true)
        .badge_field("uidBadge")
        .tag_field("tag")
        .meta_field("meta")
        .row_action(UiActionSpec::remote("inspect_user").with_from_row("name", "name"))
        .menu_actions(user_menu_actions(lang))
        .build()
}

fn open_group_editor_from_row() -> UiActionSpec {
    UiActionSpec::open_sheet("group_editor")
        .with_set("fromDetail", false)
        .with_set("draftGroupIsEdit", true)
        .with_set("draftGroupSystem", false)
        .with_from_row("draftGroupName", "name")
        .with_from_row("draftGroupMembers", "membersCsv")
        .with_from_row("origGroupMembers", "membersCsv")
}

fn group_menu_actions(lang: Lang) -> Vec<UiItemMenuAction> {
    vec![
        UiItemMenuAction::new(
            pick_zh_tw(lang, "Details", "详情", "詳情"),
            UiActionSpec::remote("inspect_group").with_from_row("name", "name"),
        )
        .icon("visibility"),
        UiItemMenuAction::new(
            pick_zh_tw(lang, "Edit", "编辑", "編輯"),
            open_group_editor_from_row(),
        )
        .icon("edit"),
        UiItemMenuAction::new(
            pick_zh_tw(lang, "Delete", "删除", "刪除"),
            UiActionSpec::remote("delete_group")
                .with_arg("fromDetail", false)
                .with_from_row("name", "name")
                .with_confirm(
                    UiConfirmSpec::new(
                        pick_zh_tw(lang, "Delete group", "删除用户组", "刪除群組"),
                        pick_zh_tw(
                            lang,
                            "Remove local group `{{name}}` (GID {{gid}})?",
                            "移除本地用户组 `{{name}}` (GID {{gid}})？",
                            "移除本機群組 `{{name}}` (GID {{gid}})？",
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

fn build_group_list(id: &str, items_key: &str, lang: Lang) -> UiNode {
    UiNode::item_list(id, items_key, "name", "name")
        .subtitle_field("subtitle")
        .subtitle_monospace(true)
        .badge_field("gidBadge")
        .tag_field("tag")
        .meta_field("meta")
        .row_action(UiActionSpec::remote("inspect_group").with_from_row("name", "name"))
        .menu_actions(group_menu_actions(lang))
        .build()
}

/// Builds the reactive `UiSpec` matching ServerBox's native `UsersPage`,
/// `UserDetailPage`, and `GroupDetailPage`.
pub fn build_spec(lang: Lang) -> UiSpec {
    let users_section = UiNode::column(
        10.0,
        vec![
            UiNode::chip_group(
                "user_filter",
                vec![
                    UiOption::new("all", pick_zh_tw(lang, "All", "全部", "全部")),
                    UiOption::new("regular", pick_zh_tw(lang, "Regular", "普通", "一般")),
                    UiOption::new("system", pick_zh_tw(lang, "System", "系统", "系統")),
                    UiOption::new("disabled", pick_zh_tw(lang, "No login", "禁止登录", "禁止登入")),
                ],
            )
            .selected(["all"])
            .bind("userFilter")
            .build(),
            UiNode::cond("visibleUsersCount")
                .truthy(false)
                .then(vec![UiNode::empty(
                    pick_zh_tw(lang, "No matching accounts", "无匹配账号", "無符合的帳號"),
                    Some("person"),
                )])
                .build(),
            UiNode::cond("regularUsersCount")
                .truthy(true)
                .then(vec![
                    UiNode::section_header_bound(
                        pick_zh_tw(lang, "Accounts", "账号", "帳號"),
                        "regularUsersCount",
                    ),
                    build_user_list("regular_users", "regularUsers", lang),
                ])
                .build(),
            UiNode::cond("systemUsersCount")
                .truthy(true)
                .then(vec![UiNode::cond("userFilter")
                    .equals(json!("all"))
                    .then(vec![UiNode::expand(
                        pick_zh_tw(lang, "System accounts", "系统账号", "系統帳號"),
                        vec![build_user_list("system_users_exp", "systemUsers", lang)],
                    )
                    .subtitle_key("systemUsersSubtitle")
                    .icon("shield")
                    .build()])
                    .otherwise(vec![
                        UiNode::section_header_bound(
                            pick_zh_tw(lang, "System accounts", "系统账号", "系統帳號"),
                            "systemUsersCount",
                        ),
                        build_user_list("system_users", "systemUsers", lang),
                    ])
                    .build()])
                .build(),
        ],
    );

    let groups_section = UiNode::column(
        10.0,
        vec![
            UiNode::chip_group(
                "group_filter",
                vec![
                    UiOption::new("all", pick_zh_tw(lang, "All", "全部", "全部")),
                    UiOption::new("regular", pick_zh_tw(lang, "Regular", "普通", "一般")),
                    UiOption::new("system", pick_zh_tw(lang, "System", "系统", "系統")),
                ],
            )
            .selected(["all"])
            .bind("groupFilter")
            .build(),
            UiNode::cond("visibleGroupsCount")
                .truthy(false)
                .then(vec![UiNode::empty(
                    pick_zh_tw(lang, "No matching groups", "无匹配用户组", "無符合的群組"),
                    Some("group"),
                )])
                .build(),
            UiNode::cond("regularGroupsCount")
                .truthy(true)
                .then(vec![
                    UiNode::section_header_bound(
                        pick_zh_tw(lang, "Groups", "用户组", "群組"),
                        "regularGroupsCount",
                    ),
                    build_group_list("regular_groups", "regularGroups", lang),
                ])
                .build(),
            UiNode::cond("systemGroupsCount")
                .truthy(true)
                .then(vec![UiNode::cond("groupFilter")
                    .equals(json!("all"))
                    .then(vec![UiNode::expand(
                        pick_zh_tw(lang, "System groups", "系统用户组", "系統群組"),
                        vec![build_group_list("system_groups_exp", "systemGroups", lang)],
                    )
                    .subtitle_key("systemGroupsSubtitle")
                    .icon("shield")
                    .build()])
                    .otherwise(vec![
                        UiNode::section_header_bound(
                            pick_zh_tw(lang, "System groups", "系统用户组", "系統群組"),
                            "systemGroupsCount",
                        ),
                        build_group_list("system_groups", "systemGroups", lang),
                    ])
                    .build()])
                .build(),
        ],
    );

    let root = UiNode::column(
        10.0,
        vec![
            UiNode::cond("unsupported")
                .truthy(true)
                .then(vec![UiNode::empty_builder(pick_zh_tw(
                    lang,
                    "Linux only",
                    "仅支持 Linux",
                    "僅支援 Linux",
                ))
                .subtitle(pick_zh_tw(
                    lang,
                    "Account and group management requires a Linux host.",
                    "账号与用户组管理需要 Linux 主机。",
                    "帳號與群組管理需要 Linux 主機。",
                ))
                .icon("person")
                .build()])
                .otherwise(vec![
                    UiNode::row_between(
                        8.0,
                        vec![
                            UiNode::badge_bound("currentUser").icon("person").build(),
                            UiNode::text_bound("summaryText").style("caption").build(),
                        ],
                    ),
                    UiNode::divider(),
                    UiNode::tabs(
                        "subject",
                        vec![
                            UiOption::new("users", pick_zh_tw(lang, "Users", "用户", "使用者")),
                            UiOption::new("groups", pick_zh_tw(lang, "Groups", "用户组", "群組")),
                        ],
                    )
                    .selected("users")
                    .bind("subject")
                    .build(),
                    UiNode::search_bar(
                        "search",
                        "search",
                        pick_zh_tw(
                            lang,
                            "Filter users or groups...",
                            "筛选用户或用户组...",
                            "篩選使用者或群組...",
                        ),
                    ),
                    UiNode::cond("subject")
                        .equals(json!("users"))
                        .then(vec![users_section])
                        .otherwise(vec![groups_section])
                        .build(),
                ])
                .build(),
        ],
    );

    let user_detail_page = UiPageSpec::new(
        pick_zh_tw(lang, "Account", "账号", "帳號"),
        UiNode::column(
            12.0,
            vec![
                UiNode::row_between(
                    8.0,
                    vec![
                        UiNode::badge_bound("detailUserName")
                            .icon("person")
                            .tone(UiTone::Primary)
                            .build(),
                        UiNode::text_bound("detailUserSubtitle")
                            .style("caption")
                            .build(),
                    ],
                ),
                UiNode::row(
                    8.0,
                    vec![
                        UiNode::button(
                            "detail_user_edit",
                            pick_zh_tw(lang, "Edit", "编辑", "編輯"),
                        )
                        .icon("edit")
                        .primary(true)
                        .action(
                            UiActionSpec::remote("prepare_edit_user")
                                .with_send_keys(["detailUserName"]),
                        )
                        .build(),
                        UiNode::cond("detailUserDeletable")
                            .truthy(true)
                            .then(vec![UiNode::button(
                                "detail_user_delete",
                                pick_zh_tw(lang, "Delete", "删除", "刪除"),
                            )
                            .icon("delete")
                            .destructive(true)
                            .action(
                                UiActionSpec::open_sheet("delete_user")
                                    .with_set("fromDetail", true)
                                    .with_set("deleteUserName", "")
                                    .with_set("deleteUserRemoveHome", false),
                            )
                            .build()])
                            .build(),
                    ],
                ),
                UiNode::settings_group(
                    Some(pick_zh_tw(lang, "Account", "账号", "帳號")),
                    vec![
                        UiNode::kv_bound("UID", "detailUserUid", true),
                        UiNode::kv_bound(
                            pick_zh_tw(lang, "Primary group", "主用户组", "主要群組"),
                            "detailUserPrimaryGroup",
                            true,
                        ),
                        UiNode::cond("detailUserExtraGroups")
                            .truthy(true)
                            .then(vec![UiNode::kv_bound(
                                pick_zh_tw(lang, "Supplementary groups", "附加用户组", "附加群組"),
                                "detailUserExtraGroups",
                                true,
                            )])
                            .build(),
                        UiNode::kv_bound(
                            pick_zh_tw(lang, "Home directory", "主目录", "家目錄"),
                            "detailUserHome",
                            true,
                        ),
                        UiNode::kv_bound(
                            pick_zh_tw(lang, "Login shell", "登录 Shell", "登入 Shell"),
                            "detailUserShell",
                            true,
                        ),
                        UiNode::cond("detailUserComment")
                            .truthy(true)
                            .then(vec![UiNode::kv_bound(
                                pick_zh_tw(lang, "Comment", "备注", "備註"),
                                "detailUserComment",
                                false,
                            )])
                            .build(),
                    ],
                ),
                UiNode::cond("detailSecurityVisible")
                    .truthy(true)
                    .then(vec![UiNode::settings_group(
                        Some(pick_zh_tw(lang, "Security", "安全", "安全性")),
                        vec![
                            UiNode::cond("detailPasswordText")
                                .truthy(true)
                                .then(vec![UiNode::kv_bound(
                                    pick_zh_tw(lang, "Password", "密码", "密碼"),
                                    "detailPasswordText",
                                    false,
                                )])
                                .build(),
                            UiNode::cond("detailSshKeysText")
                                .truthy(true)
                                .then(vec![UiNode::kv_bound(
                                    pick_zh_tw(lang, "SSH keys", "SSH 密钥", "SSH 金鑰"),
                                    "detailSshKeysText",
                                    true,
                                )])
                                .build(),
                            UiNode::cond("detailSudoRule")
                                .truthy(true)
                                .then(vec![UiNode::kv_bound("Sudo", "detailSudoRule", true)])
                                .build(),
                            UiNode::cond("detailExpiresText")
                                .truthy(true)
                                .then(vec![UiNode::kv_bound(
                                    pick_zh_tw(lang, "Expires", "过期时间", "到期時間"),
                                    "detailExpiresText",
                                    false,
                                )])
                                .build(),
                        ],
                    )])
                    .build(),
                UiNode::cond("detailUserIsRoot")
                    .truthy(true)
                    .then(vec![UiNode::banner(pick_zh_tw(
                        lang,
                        "Superuser",
                        "超级用户",
                        "超級使用者",
                    ))
                    .icon("warning")
                    .title(pick_zh_tw(
                        lang,
                        "Changes to root affect administrative access across the host.",
                        "修改 root 会影响整台主机的管理权限。",
                        "修改 root 會影響整台主機的管理權限。",
                    ))
                    .tone(UiTone::Warning)
                    .build()])
                    .build(),
            ],
        ),
    );

    let group_detail_page = UiPageSpec::new(
        pick_zh_tw(lang, "Group", "用户组", "群組"),
        UiNode::column(
            12.0,
            vec![
                UiNode::row_between(
                    8.0,
                    vec![
                        UiNode::badge_bound("detailGroupName")
                            .icon("group")
                            .tone(UiTone::Primary)
                            .build(),
                        UiNode::text_bound("detailGroupSubtitle")
                            .style("caption")
                            .build(),
                    ],
                ),
                UiNode::row(
                    8.0,
                    vec![
                        UiNode::cond("detailGroupEditable")
                            .truthy(true)
                            .then(vec![UiNode::button(
                                "detail_group_edit",
                                pick_zh_tw(lang, "Edit", "编辑", "編輯"),
                            )
                            .icon("edit")
                            .primary(true)
                            .action(
                                UiActionSpec::remote("prepare_edit_group")
                                    .with_send_keys(["detailGroupName"]),
                            )
                            .build()])
                            .build(),
                        UiNode::cond("detailGroupDeletable")
                            .truthy(true)
                            .then(vec![UiNode::button(
                                "detail_group_delete",
                                pick_zh_tw(lang, "Delete", "删除", "刪除"),
                            )
                            .icon("delete")
                            .destructive(true)
                            .action(
                                UiActionSpec::remote("delete_group")
                                    .with_arg("fromDetail", true)
                                    .with_send_keys(["detailGroupName"])
                                    .with_confirm(
                                        UiConfirmSpec::new(
                                            pick_zh_tw(lang, "Delete group", "删除用户组", "刪除群組"),
                                            pick_zh_tw(
                                                lang,
                                                "Remove local group `{{detailGroupName}}`?",
                                                "移除本地用户组 `{{detailGroupName}}`？",
                                                "移除本機群組 `{{detailGroupName}}`？",
                                            ),
                                        )
                                        .confirm_label(pick_zh_tw(lang, "Delete", "删除", "刪除"))
                                        .destructive(true),
                                    ),
                            )
                            .build()])
                            .build(),
                    ],
                ),
                UiNode::settings_group(
                    Some(pick_zh_tw(lang, "Group", "用户组", "群組")),
                    vec![
                        UiNode::kv_bound("GID", "detailGroupGid", true),
                        UiNode::kv_bound(
                            pick_zh_tw(lang, "Source", "来源", "來源"),
                            "detailGroupSource",
                            false,
                        ),
                        UiNode::cond("detailGroupPrimaryMembers")
                            .truthy(true)
                            .then(vec![UiNode::kv_bound(
                                pick_zh_tw(lang, "Primary members", "主组成员", "主要成員"),
                                "detailGroupPrimaryMembers",
                                true,
                            )])
                            .build(),
                        UiNode::kv_bound(
                            pick_zh_tw(lang, "Members", "成员", "成員"),
                            "detailGroupMembers",
                            true,
                        ),
                    ],
                ),
                UiNode::cond("detailGroupIsRoot")
                    .truthy(true)
                    .then(vec![UiNode::banner(pick_zh_tw(
                        lang,
                        "Root group",
                        "root 用户组",
                        "root 群組",
                    ))
                    .icon("warning")
                    .title(pick_zh_tw(
                        lang,
                        "Changes to group root affect privileged permissions.",
                        "修改 root 用户组会影响特权权限。",
                        "修改 root 群組會影響特權權限。",
                    ))
                    .tone(UiTone::Warning)
                    .build()])
                    .build(),
            ],
        ),
    );

    let user_editor_sheet = UiSheetSpec::new(
        pick_zh_tw(lang, "Account", "账号", "帳號"),
        UiNode::column(
            10.0,
            vec![
                UiNode::cond("draftUserIsEdit")
                    .truthy(true)
                    .then(vec![UiNode::kv_bound(
                        pick_zh_tw(lang, "Username", "用户名", "使用者名稱"),
                        "draftUserName",
                        true,
                    )])
                    .otherwise(vec![UiNode::input("draft_user_name")
                        .label(pick_zh_tw(lang, "Username", "用户名", "使用者名稱"))
                        .placeholder("deploy")
                        .bind("draftUserName")
                        .build()])
                    .build(),
                UiNode::input("draft_user_comment")
                    .label(pick_zh_tw(lang, "Comment / Full name", "备注 / 全名", "備註 / 全名"))
                    .placeholder(pick_zh_tw(lang, "Optional description", "可选备注", "選填說明"))
                    .bind("draftUserComment")
                    .build(),
                UiNode::input("draft_user_home")
                    .label(pick_zh_tw(lang, "Home directory", "主目录", "家目錄"))
                    .placeholder("/home/deploy")
                    .bind("draftUserHome")
                    .build(),
                UiNode::input("draft_user_shell")
                    .label(pick_zh_tw(lang, "Login shell", "登录 Shell", "登入 Shell"))
                    .placeholder("/bin/bash")
                    .bind("draftUserShell")
                    .build(),
                UiNode::input("draft_user_primary_group")
                    .label(pick_zh_tw(lang, "Primary group", "主用户组", "主要群組"))
                    .placeholder(pick_zh_tw(lang, "Leave blank for default", "留空使用默认", "留空使用預設"))
                    .bind("draftUserPrimaryGroup")
                    .build(),
                UiNode::input("draft_user_extra_groups")
                    .label(pick_zh_tw(
                        lang,
                        "Supplementary groups (comma-separated)",
                        "附加用户组（逗号分隔）",
                        "附加群組（逗號分隔）",
                    ))
                    .placeholder("sudo, docker")
                    .bind("draftUserExtraGroups")
                    .build(),
                UiNode::input("draft_user_password")
                    .label(pick_zh_tw(lang, "Password", "密码", "密碼"))
                    .placeholder(pick_zh_tw(lang, "Leave blank to keep unchanged", "留空保持不变", "留空保持不變"))
                    .bind("draftUserPassword")
                    .obscure(true)
                    .build(),
                UiNode::cond("draftUserIsEdit")
                    .truthy(true)
                    .then(vec![UiNode::switch(
                        "draft_user_move_home",
                        pick_zh_tw(lang, "Move existing home directory", "移动现有主目录", "移動現有家目錄"),
                    )
                    .bind("draftUserMoveHome")
                    .build()])
                    .otherwise(vec![
                        UiNode::switch(
                            "draft_user_create_home",
                            pick_zh_tw(lang, "Create home directory", "创建主目录", "建立家目錄"),
                        )
                        .value(true)
                        .bind("draftUserCreateHome")
                        .build(),
                        UiNode::switch(
                            "draft_user_system",
                            pick_zh_tw(lang, "System account", "系统账号", "系統帳號"),
                        )
                        .subtitle(pick_zh_tw(lang, "UID below UID_MIN", "UID 小于 UID_MIN", "UID 小於 UID_MIN"))
                        .bind("draftUserSystem")
                        .build(),
                    ])
                    .build(),
            ],
        ),
    )
    .submit(
        pick_zh_tw(lang, "Save", "保存", "儲存"),
        UiActionSpec::remote("save_user").with_send_keys([
            "fromDetail",
            "draftUserIsEdit",
            "draftUserName",
            "draftUserComment",
            "draftUserHome",
            "draftUserShell",
            "draftUserPrimaryGroup",
            "draftUserExtraGroups",
            "draftUserPassword",
            "draftUserCreateHome",
            "draftUserMoveHome",
            "draftUserSystem",
            "origUserComment",
            "origUserHome",
            "origUserShell",
            "origUserPrimaryGroup",
            "origUserExtraGroups",
        ]),
    );

    let delete_user_sheet = UiSheetSpec::new(
        pick_zh_tw(lang, "Delete account", "删除账号", "刪除帳號"),
        UiNode::column(
            10.0,
            vec![
                UiNode::cond("fromDetail")
                    .truthy(true)
                    .then(vec![UiNode::kv_bound(
                        pick_zh_tw(lang, "Account", "账号", "帳號"),
                        "detailUserName",
                        true,
                    )])
                    .otherwise(vec![UiNode::kv_bound(
                        pick_zh_tw(lang, "Account", "账号", "帳號"),
                        "deleteUserName",
                        true,
                    )])
                    .build(),
                UiNode::switch(
                    "delete_user_remove_home",
                    pick_zh_tw(
                        lang,
                        "Remove home directory and mail spool",
                        "删除主目录和邮件队列",
                        "刪除家目錄與郵件佇列",
                    ),
                )
                .subtitle(pick_zh_tw(lang, "Runs userdel -r", "执行 userdel -r", "執行 userdel -r"))
                .bind("deleteUserRemoveHome")
                .build(),
            ],
        ),
    )
    .submit(
        pick_zh_tw(lang, "Delete", "删除", "刪除"),
        UiActionSpec::remote("delete_user").with_send_keys([
            "fromDetail",
            "deleteUserName",
            "detailUserName",
            "deleteUserRemoveHome",
        ]),
    )
    .destructive(true);

    let group_editor_sheet = UiSheetSpec::new(
        pick_zh_tw(lang, "Group", "用户组", "群組"),
        UiNode::column(
            10.0,
            vec![
                UiNode::cond("draftGroupIsEdit")
                    .truthy(true)
                    .then(vec![UiNode::kv_bound(
                        pick_zh_tw(lang, "Group name", "用户组名", "群組名稱"),
                        "draftGroupName",
                        true,
                    )])
                    .otherwise(vec![
                        UiNode::input("draft_group_name")
                            .label(pick_zh_tw(lang, "Group name", "用户组名", "群組名稱"))
                            .placeholder("devs")
                            .bind("draftGroupName")
                            .build(),
                        UiNode::switch(
                            "draft_group_system",
                            pick_zh_tw(lang, "System group", "系统用户组", "系統群組"),
                        )
                        .subtitle(pick_zh_tw(lang, "GID below GID_MIN", "GID 小于 GID_MIN", "GID 小於 GID_MIN"))
                        .bind("draftGroupSystem")
                        .build(),
                    ])
                    .build(),
                UiNode::input("draft_group_members")
                    .label(pick_zh_tw(
                        lang,
                        "Members (comma-separated)",
                        "成员（逗号分隔）",
                        "成員（逗號分隔）",
                    ))
                    .placeholder("alice, bob")
                    .bind("draftGroupMembers")
                    .build(),
            ],
        ),
    )
    .submit(
        pick_zh_tw(lang, "Save", "保存", "儲存"),
        UiActionSpec::remote("save_group").with_send_keys([
            "fromDetail",
            "draftGroupIsEdit",
            "draftGroupName",
            "draftGroupMembers",
            "draftGroupSystem",
            "origGroupMembers",
        ]),
    );

    UiSpec::new(root)
        .state("unsupported", false)
        .state("currentUser", "users")
        .state("summaryText", "")
        .state("subject", "users")
        .state("search", "")
        .state("userFilter", "all")
        .state("groupFilter", "all")
        .state("users", json!([]))
        .state("groups", json!([]))
        .state("systemUsersSubtitle", "")
        .state("systemGroupsSubtitle", "")
        // User detail state
        .state("detailUserName", "")
        .state("detailUserSubtitle", "")
        .state("detailUserUid", "")
        .state("detailUserPrimaryGroup", "")
        .state("detailUserExtraGroups", "")
        .state("detailUserHome", "")
        .state("detailUserShell", "")
        .state("detailUserComment", "")
        .state("detailUserIsRoot", false)
        .state("detailUserDeletable", false)
        .state("detailSecurityVisible", false)
        .state("detailPasswordText", "")
        .state("detailSshKeysText", "")
        .state("detailSudoRule", "")
        .state("detailExpiresText", "")
        // Group detail state
        .state("detailGroupName", "")
        .state("detailGroupSubtitle", "")
        .state("detailGroupGid", "")
        .state("detailGroupSource", "")
        .state("detailGroupPrimaryMembers", "")
        .state("detailGroupMembers", "")
        .state("detailGroupIsRoot", false)
        .state("detailGroupEditable", false)
        .state("detailGroupDeletable", false)
        // Draft states
        .state("fromDetail", false)
        .state("draftUserIsEdit", false)
        .state("draftUserName", "")
        .state("draftUserComment", "")
        .state("draftUserHome", "")
        .state("draftUserShell", "/bin/bash")
        .state("draftUserPrimaryGroup", "")
        .state("draftUserExtraGroups", "")
        .state("draftUserPassword", "")
        .state("draftUserCreateHome", true)
        .state("draftUserMoveHome", false)
        .state("draftUserSystem", false)
        .state("origUserComment", "")
        .state("origUserHome", "")
        .state("origUserShell", "")
        .state("origUserPrimaryGroup", "")
        .state("origUserExtraGroups", "")
        .state("deleteUserName", "")
        .state("deleteUserRemoveHome", false)
        .state("draftGroupIsEdit", false)
        .state("draftGroupName", "")
        .state("draftGroupMembers", "")
        .state("draftGroupSystem", false)
        .state("origGroupMembers", "")
        // Derived reactive pipelines (evaluated locally at 0ms in Riverpod / Svelte 5)
        .derived(
            UiDerived::new("searchedUsers", "users").op(UiDerivedOp::search(
                "search",
                ["name", "uidBadge", "comment", "home", "shell", "extraGroupsCsv"],
            )),
        )
        .derived(
            UiDerived::new("visibleUsers", "searchedUsers")
                .op(UiDerivedOp::filter_eq("filterBucket")
                    .with_value_key("userFilter")
                    .with_ignore_values(["all", "disabled"]))
                .op(UiDerivedOp::filter_eq("loginBucket")
                    .with_value_key("userFilter")
                    .with_ignore_values(["all", "regular", "system"])),
        )
        .derived(
            UiDerived::new("regularUsers", "visibleUsers")
                .op(UiDerivedOp::filter_eq("filterBucket").with_value("regular")),
        )
        .derived(
            UiDerived::new("systemUsers", "visibleUsers")
                .op(UiDerivedOp::filter_eq("filterBucket").with_value("system")),
        )
        .derived(UiDerived::new("visibleUsersCount", "visibleUsers").op(UiDerivedOp::count()))
        .derived(UiDerived::new("regularUsersCount", "regularUsers").op(UiDerivedOp::count()))
        .derived(UiDerived::new("systemUsersCount", "systemUsers").op(UiDerivedOp::count()))
        .derived(
            UiDerived::new("searchedGroups", "groups").op(UiDerivedOp::search(
                "search",
                ["name", "gidBadge", "membersCsv", "primaryMembersCsv"],
            )),
        )
        .derived(
            UiDerived::new("visibleGroups", "searchedGroups").op(
                UiDerivedOp::filter_eq("filterBucket")
                    .with_value_key("groupFilter")
                    .with_ignore_values(["all"]),
            ),
        )
        .derived(
            UiDerived::new("regularGroups", "visibleGroups")
                .op(UiDerivedOp::filter_eq("filterBucket").with_value("regular")),
        )
        .derived(
            UiDerived::new("systemGroups", "visibleGroups")
                .op(UiDerivedOp::filter_eq("filterBucket").with_value("system")),
        )
        .derived(UiDerived::new("visibleGroupsCount", "visibleGroups").op(UiDerivedOp::count()))
        .derived(UiDerived::new("regularGroupsCount", "regularGroups").op(UiDerivedOp::count()))
        .derived(UiDerived::new("systemGroupsCount", "systemGroups").op(UiDerivedOp::count()))
        .page("user_detail", user_detail_page)
        .page("group_detail", group_detail_page)
        .sheet("user_editor", user_editor_sheet)
        .sheet("delete_user", delete_user_sheet)
        .sheet("group_editor", group_editor_sheet)
        .header_action(UiHeaderAction::new(
            "add_group",
            pick_zh_tw(lang, "Add group", "添加用户组", "新增群組"),
            "group_add",
            UiActionSpec::open_sheet("group_editor")
                .with_set("fromDetail", false)
                .with_set("draftGroupIsEdit", false)
                .with_set("draftGroupName", "")
                .with_set("draftGroupMembers", "")
                .with_set("draftGroupSystem", false),
        ))
        .fab(UiFabSpec::new(
            pick_zh_tw(lang, "Add user", "添加用户", "新增使用者"),
            "person_add",
            UiActionSpec::open_sheet("user_editor")
                .with_set("fromDetail", false)
                .with_set("draftUserIsEdit", false)
                .with_set("draftUserName", "")
                .with_set("draftUserComment", "")
                .with_set("draftUserHome", "")
                .with_set("draftUserShell", "/bin/bash")
                .with_set("draftUserPrimaryGroup", "")
                .with_set("draftUserExtraGroups", "")
                .with_set("draftUserPassword", "")
                .with_set("draftUserCreateHome", true)
                .with_set("draftUserMoveHome", false)
                .with_set("draftUserSystem", false),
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
        assert!(json.contains("\"user_detail\""));
        assert!(json.contains("\"group_detail\""));
        assert!(json.contains("\"user_editor\""));
        assert!(json.contains("\"group_editor\""));
        assert!(json.contains("\"delete_user\""));
        assert!(json.contains("\"deleteUserName\":\"\""));
        assert!(build_spec(Lang::Zh).to_json().unwrap().contains("系统账号"));
    }
}

#[cfg(target_arch = "wasm32")]
mod guest {
    wit_bindgen::generate!({
        path: ["../../crates/sbm_app_runtime/wit", "wit"],
        world: "serverbox:users/users",
        generate_all,
    });

    use crate::build_spec;
    use crate::model::{
        GroupDraft, LIST_SCRIPT, NOBODY_ID, PasswordState, SystemGroup, SystemUser, UserCatalog,
        UserDraft, UserEditBaseline, UserError, chpasswd_stdin, create_command, delete_command,
        detail_script, edit_command, format_days_ymd, group_add_command, group_delete_command,
        group_edit_command, group_set_members_command, merge_group_edit, merge_user_edit,
        parse_csv_names, parse_detail, parse_list,
    };
    use exports::serverbox::users::api::Guest as ApiGuest;
    use exports::sbm::app::ui::Guest as UiGuest;
    use sbm::app::{root, shell};
    use sbm::app::types::Error;
    use sbm_plugin_sdk::i18n::{Lang, pick_zh_tw};
    use sbm_plugin_sdk::secret::{wipe_bytes, wipe_string};
    use sbm_plugin_sdk::{UiActionResult, UiNode, UiTone};
    use serde_json::{Value, json};

    struct UsersPlugin;

    fn is_monitor_sudo_error(err: &Error) -> bool {
        matches!(err, Error::PermissionDenied(m) if sbm_plugin_sdk::is_monitor_sudo_denied(m))
    }

    fn map_user_err(err: UserError) -> Error {
        match err {
            UserError::UnsupportedOs => Error::Unavailable(err.message().into()),
            UserError::CurrentUserUnknown => Error::Internal(err.message().into()),
            _ => Error::InvalidArgument(err.message().into()),
        }
    }

    enum CatalogRead {
        Ok(UserCatalog),
        UnsupportedOs,
    }

    fn read_catalog() -> Result<CatalogRead, Error> {
        let out = shell::exec(LIST_SCRIPT, None)?;
        if out.status != 0 {
            let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
            return Err(Error::Internal(if stderr.is_empty() {
                format!("Failed to list users (exit {})", out.status)
            } else {
                stderr
            }));
        }
        let stdout = String::from_utf8_lossy(&out.stdout);
        match parse_list(&stdout) {
            Ok(cat) => Ok(CatalogRead::Ok(cat)),
            Err(UserError::UnsupportedOs) => Ok(CatalogRead::UnsupportedOs),
            Err(e) => Err(map_user_err(e)),
        }
    }

    fn finish_after_mutation(
        success_msg: String,
        close_sheet: bool,
        pop_page: bool,
        clear_password: bool,
        lang: Lang,
    ) -> UiActionResult {
        let (mut out, toast_tone, toast_msg) = match load_snapshot(lang) {
            Ok(snap) => (snap, UiTone::Success, success_msg),
            Err(err) => (
                UiActionResult::new(),
                UiTone::Warning,
                match lang {
                    Lang::Zh => format!("{success_msg}，但刷新失败 ({err:?})。请点击刷新重试。"),
                    Lang::ZhTw => format!("{success_msg}，但重新整理失敗 ({err:?})。請點擊重新整理重試。"),
                    _ => format!("{success_msg}, but refresh failed ({err:?}). Tap Refresh to reload."),
                },
            ),
        };
        if clear_password {
            out = out.set("draftUserPassword", "");
        }
        if close_sheet {
            out = out.close_sheet();
        }
        if pop_page {
            out = out.pop_page();
        }
        out.toast(toast_tone, toast_msg)
    }

    fn require_catalog() -> Result<UserCatalog, Error> {
        match read_catalog()? {
            CatalogRead::Ok(cat) => Ok(cat),
            CatalogRead::UnsupportedOs => Err(map_user_err(UserError::UnsupportedOs)),
        }
    }

    fn error_detail(err: Error) -> String {
        match err {
            Error::FailedPrecondition(detail)
            | Error::Internal(detail)
            | Error::InvalidArgument(detail)
            | Error::NotFound(detail)
            | Error::Unavailable(detail) => detail,
            other => format!("{other:?}"),
        }
    }

    fn run_root_script(script: &str) -> Result<(), Error> {
        let out = root::exec(script)?;
        if out.status != 0 {
            let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
            let fallback = String::from_utf8_lossy(&out.stdout).trim().to_string();
            let detail = if !err.is_empty() {
                err
            } else if !fallback.is_empty() {
                fallback
            } else {
                format!("Command exited with status {}", out.status)
            };
            return Err(Error::FailedPrecondition(detail));
        }
        Ok(())
    }

    fn run_root_script_stdin(script: &str, stdin: &mut String) -> Result<(), Error> {
        let mut buf = stdin.as_bytes().to_vec();
        wipe_string(stdin);
        let res = root::exec_stdin(script, &buf);
        wipe_bytes(&mut buf);
        let out = res?;
        if out.status != 0 {
            let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
            let fallback = String::from_utf8_lossy(&out.stdout).trim().to_string();
            let detail = if !err.is_empty() {
                err
            } else if !fallback.is_empty() {
                fallback
            } else {
                format!("Command exited with status {}", out.status)
            };
            return Err(Error::FailedPrecondition(detail));
        }
        Ok(())
    }

    fn user_row(user: &SystemUser, uid_min: u32, lang: Lang) -> Value {
        let is_system = user.is_system(uid_min);
        let disabled = user.login_disabled();
        let tag = if user.is_root() {
            pick_zh_tw(lang, "Root", "Root", "Root")
        } else if user.is_admin() {
            pick_zh_tw(lang, "Admin", "管理员", "管理員")
        } else if disabled {
            pick_zh_tw(lang, "No login", "禁止登录", "禁止登入")
        } else {
            ""
        };
        let extra_csv = user.supplementary_groups.join(", ");
        let mut meta_parts = Vec::new();
        if let Some(pg) = &user.primary_group {
            meta_parts.push(pg.clone());
        }
        if !user.supplementary_groups.is_empty() {
            meta_parts.push(format!("+{}", user.supplementary_groups.len()));
        }
        if !user.comment.is_empty() {
            meta_parts.push(user.comment.clone());
        }
        json!({
            "name": user.name,
            "uid": user.uid,
            "uidBadge": format!("UID {}", user.uid),
            "comment": user.comment,
            "home": user.home,
            "shell": user.shell,
            "primaryGroup": user.primary_group.clone().unwrap_or_default(),
            "extraGroupsCsv": extra_csv,
            "subtitle": format!("{} · {}", user.home, user.shell),
            "tag": tag,
            "meta": meta_parts.join(" · "),
            "filterBucket": if is_system { "system" } else { "regular" },
            "loginBucket": if disabled { "disabled" } else { "enabled" },
        })
    }

    fn group_row(group: &SystemGroup, gid_min: u32, lang: Lang) -> Value {
        let is_system = group.is_system(gid_min);
        let members_csv = group.members.join(", ");
        let primary_csv = group.primary_members.join(", ");
        let subtitle = if group.members.is_empty() {
            pick_zh_tw(lang, "No supplementary members", "无附加成员", "無附加成員").to_string()
        } else {
            group.members.join(", ")
        };
        let meta = if group.primary_members.is_empty() {
            String::new()
        } else {
            let joined = group.primary_members.join(", ");
            match lang {
                Lang::Zh => format!("主组: {joined}"),
                Lang::ZhTw => format!("主群組: {joined}"),
                _ => format!("Primary: {joined}"),
            }
        };
        let tag = if group.is_root() {
            pick_zh_tw(lang, "Root", "Root", "Root")
        } else if !group.local {
            pick_zh_tw(lang, "External", "外部", "外部")
        } else {
            ""
        };
        json!({
            "name": group.name,
            "gid": group.gid,
            "gidBadge": format!("GID {}", group.gid),
            "membersCsv": members_csv,
            "primaryMembersCsv": primary_csv,
            "subtitle": subtitle,
            "tag": tag,
            "meta": meta,
            "local": group.local,
            "filterBucket": if is_system { "system" } else { "regular" },
        })
    }

    fn build_snapshot(cat: &UserCatalog, lang: Lang) -> UiActionResult {
        let user_rows: Vec<Value> = cat.users.iter().map(|u| user_row(u, cat.uid_min, lang)).collect();
        let group_rows: Vec<Value> = cat.groups.iter().map(|g| group_row(g, cat.gid_min, lang)).collect();
        let sys_users = cat.users.iter().filter(|u| u.is_system(cat.uid_min)).count();
        let sys_groups = cat.groups.iter().filter(|g| g.is_system(cat.gid_min)).count();
        let reg_users = cat.users.len().saturating_sub(sys_users);

        let summary_text = match lang {
            Lang::Zh => format!("{reg_users} 普通 · {} 用户 · {} 用户组", cat.users.len(), cat.groups.len()),
            Lang::ZhTw => format!("{reg_users} 一般 · {} 使用者 · {} 群組", cat.users.len(), cat.groups.len()),
            _ => format!("{reg_users} regular · {} users · {} groups", cat.users.len(), cat.groups.len()),
        };
        let sys_users_sub = match lang {
            Lang::Zh => format!("{sys_users} 个账号低于 UID {} 或为 {NOBODY_ID}", cat.uid_min),
            Lang::ZhTw => format!("{sys_users} 個帳號低於 UID {} 或為 {NOBODY_ID}", cat.uid_min),
            _ => format!("{sys_users} accounts below UID {} or UID {NOBODY_ID}", cat.uid_min),
        };
        let sys_groups_sub = match lang {
            Lang::Zh => format!("{sys_groups} 个用户组低于 GID {} 或为 {NOBODY_ID}", cat.gid_min),
            Lang::ZhTw => format!("{sys_groups} 個群組低於 GID {} 或為 {NOBODY_ID}", cat.gid_min),
            _ => format!("{sys_groups} groups below GID {} or GID {NOBODY_ID}", cat.gid_min),
        };

        UiActionResult::new()
            .set("unsupported", false)
            .set("currentUser", cat.current_user.clone())
            .set("summaryText", summary_text)
            .set("users", json!(user_rows))
            .set("groups", json!(group_rows))
            .set("systemUsersSubtitle", sys_users_sub)
            .set("systemGroupsSubtitle", sys_groups_sub)
    }

    fn load_snapshot(lang: Lang) -> Result<UiActionResult, Error> {
        match read_catalog()? {
            CatalogRead::Ok(cat) => Ok(build_snapshot(&cat, lang)),
            CatalogRead::UnsupportedOs => Ok(UiActionResult::new().set("unsupported", true)),
        }
    }

    fn password_text(state: PasswordState, changed_days: Option<i64>, lang: Lang) -> String {
        let label = match state {
            PasswordState::Set => pick_zh_tw(lang, "Set", "已设置", "已設定"),
            PasswordState::Locked => pick_zh_tw(lang, "Locked", "已锁定", "已鎖定"),
            PasswordState::None => pick_zh_tw(lang, "No password", "无密码", "無密碼"),
        };
        match changed_days {
            Some(days) => {
                let ymd = format_days_ymd(days);
                match lang {
                    Lang::Zh => format!("{label} · 修改于 {ymd}"),
                    Lang::ZhTw => format!("{label} · 修改於 {ymd}"),
                    _ => format!("{label} · changed {ymd}"),
                }
            }
            None => label.to_string(),
        }
    }

    impl ApiGuest for UsersPlugin {
        fn list_catalog() -> Result<String, Error> {
            let cat = require_catalog()?;
            serde_json::to_string(&cat).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    impl UiGuest for UsersPlugin {
        fn spec() -> Result<String, Error> {
            build_spec(crate::Lang::from_tag(&sbm::app::host::locale()))
                .to_json()
                .map_err(|e| Error::Internal(e.to_string()))
        }

        fn action(action_id: String, payload: String) -> Result<String, Error> {
            let lang = Lang::from_tag(&sbm::app::host::locale());
            let args: Value = serde_json::from_str(&payload).unwrap_or_else(|_| json!({}));
            let res = match action_id.as_str() {
                "load" => load_snapshot(lang)?,
                "inspect_user" => {
                    let name = args["name"].as_str().unwrap_or_default();
                    let cat = require_catalog()?;
                    let user = cat
                        .find(name)
                        .ok_or_else(|| Error::NotFound(format!("user '{name}' not found")))?;
                    let script = detail_script(user).map_err(map_user_err)?;
                    let detail = shell::exec(&script, None)
                        .ok()
                        .map(|o| parse_detail(&String::from_utf8_lossy(&o.stdout), &user.name));

                    let mut sub = Vec::new();
                    if user.is_root() {
                        sub.push(pick_zh_tw(lang, "Superuser", "超级用户", "超級使用者"));
                    } else if user.is_system(cat.uid_min) {
                        sub.push(pick_zh_tw(lang, "System", "系统", "系統"));
                    }
                    sub.push(if user.login_disabled() {
                        pick_zh_tw(lang, "No login", "禁止登录", "禁止登入")
                    } else {
                        pick_zh_tw(lang, "Login enabled", "允许登录", "允許登入")
                    });

                    let primary_group = match &user.primary_group {
                        Some(pg) => format!("{pg} (GID {})", user.gid),
                        None => user.gid.to_string(),
                    };

                    let mut out = UiActionResult::new()
                        .set("detailUserName", user.name.clone())
                        .set("detailUserSubtitle", sub.join(" · "))
                        .set("detailUserUid", user.uid.to_string())
                        .set("detailUserPrimaryGroup", primary_group)
                        .set("detailUserExtraGroups", user.supplementary_groups.join(" · "))
                        .set("detailUserHome", user.home.clone())
                        .set("detailUserShell", user.shell.clone())
                        .set("detailUserComment", user.comment.clone())
                        .set("detailUserIsRoot", user.is_root())
                        .set(
                            "detailUserDeletable",
                            user.delete_refusal(Some(&cat.current_user)).is_none(),
                        )
                        .set("deleteUserName", user.name.clone());

                    if let Some(d) = detail.filter(|d| !d.is_empty()) {
                        let pw = d
                            .password_state
                            .map(|s| password_text(s, d.password_changed_days, lang))
                            .unwrap_or_default();
                        let keys = d
                            .ssh_key_types
                            .map(|k| {
                                let total = d.ssh_key_count.unwrap_or(k.len());
                                if total == 0 {
                                    "0".to_string()
                                } else {
                                    format!("{total} ({})", k.join(", "))
                                }
                            })
                            .unwrap_or_default();
                        let expires = if d.never_expires {
                            pick_zh_tw(lang, "Never", "永不过期", "永不過期").to_string()
                        } else if d.expires_days == Some(0) {
                            pick_zh_tw(
                                lang,
                                "Expired (1970-01-01)",
                                "已过期 (1970-01-01)",
                                "已過期 (1970-01-01)",
                            )
                            .to_string()
                        } else if let Some(days) = d.expires_days {
                            format_days_ymd(days)
                        } else {
                            String::new()
                        };
                        out = out
                            .set("detailSecurityVisible", true)
                            .set("detailPasswordText", pw)
                            .set("detailSshKeysText", keys)
                            .set("detailSudoRule", d.sudo_rule.unwrap_or_default())
                            .set("detailExpiresText", expires);
                    } else {
                        out = out
                            .set("detailSecurityVisible", false)
                            .set("detailPasswordText", "")
                            .set("detailSshKeysText", "")
                            .set("detailSudoRule", "")
                            .set("detailExpiresText", "");
                    }
                    out.push_page("user_detail")
                }
                "inspect_group" => {
                    let name = args["name"].as_str().unwrap_or_default();
                    let cat = require_catalog()?;
                    let group = cat
                        .find_group(name)
                        .ok_or_else(|| Error::NotFound(format!("group '{name}' not found")))?;
                    let mut sub = Vec::new();
                    if group.is_system(cat.gid_min) && !group.is_root() {
                        sub.push(pick_zh_tw(lang, "System", "系统", "系統").to_string());
                    }
                    sub.push(format!("GID {}", group.gid));

                    UiActionResult::new()
                        .set("detailGroupName", group.name.clone())
                        .set("detailGroupSubtitle", sub.join(" · "))
                        .set("detailGroupGid", group.gid.to_string())
                        .set(
                            "detailGroupSource",
                            if group.local {
                                pick_zh_tw(lang, "Local (/etc/group)", "本地 (/etc/group)", "本機 (/etc/group)")
                            } else {
                                pick_zh_tw(lang, "External (NSS)", "外部 (NSS)", "外部 (NSS)")
                            },
                        )
                        .set("detailGroupPrimaryMembers", group.primary_members.join(" · "))
                        .set(
                            "detailGroupMembers",
                            if group.members.is_empty() {
                                "—".to_string()
                            } else {
                                group.members.join(" · ")
                            },
                        )
                        .set("detailGroupIsRoot", group.is_root())
                        .set("detailGroupEditable", group.local)
                        .set("detailGroupDeletable", group.delete_refusal().is_none())
                        .push_page("group_detail")
                }
                "prepare_edit_user" => {
                    let name = args["detailUserName"].as_str().unwrap_or_default();
                    let cat = require_catalog()?;
                    let user = cat
                        .find(name)
                        .ok_or_else(|| Error::NotFound(format!("user '{name}' not found")))?;
                    let pg = user.primary_group.clone().unwrap_or_default();
                    let extra = user.supplementary_groups.join(", ");
                    UiActionResult::new()
                        .set("fromDetail", true)
                        .set("draftUserIsEdit", true)
                        .set("draftUserName", user.name.clone())
                        .set("draftUserComment", user.comment.clone())
                        .set("draftUserHome", user.home.clone())
                        .set("draftUserShell", user.shell.clone())
                        .set("draftUserPrimaryGroup", pg.clone())
                        .set("draftUserExtraGroups", extra.clone())
                        .set("origUserComment", user.comment.clone())
                        .set("origUserHome", user.home.clone())
                        .set("origUserShell", user.shell.clone())
                        .set("origUserPrimaryGroup", pg)
                        .set("origUserExtraGroups", extra)
                        .set("draftUserPassword", "")
                        .set("draftUserMoveHome", false)
                        .set("draftUserCreateHome", true)
                        .set("draftUserSystem", false)
                        .open_sheet("user_editor")
                }
                "prepare_edit_group" => {
                    let name = args["detailGroupName"].as_str().unwrap_or_default();
                    let cat = require_catalog()?;
                    let group = cat
                        .find_group(name)
                        .ok_or_else(|| Error::NotFound(format!("group '{name}' not found")))?;
                    if !group.local {
                        return Err(map_user_err(UserError::GroupNotLocal));
                    }
                    let members = group.members.join(", ");
                    UiActionResult::new()
                        .set("fromDetail", true)
                        .set("draftGroupIsEdit", true)
                        .set("draftGroupName", group.name.clone())
                        .set("draftGroupMembers", members.clone())
                        .set("origGroupMembers", members)
                        .set("draftGroupSystem", false)
                        .open_sheet("group_editor")
                }
                "save_user" => {
                    let from_detail = args["fromDetail"].as_bool().unwrap_or(false);
                    let is_edit = args["draftUserIsEdit"].as_bool().unwrap_or(false);
                    let pw_raw = args["draftUserPassword"].as_str().unwrap_or_default();
                    let mut draft = UserDraft {
                        name: args["draftUserName"].as_str().unwrap_or_default().trim().into(),
                        comment: args["draftUserComment"].as_str().unwrap_or_default().into(),
                        home: args["draftUserHome"].as_str().unwrap_or_default().trim().into(),
                        shell: args["draftUserShell"].as_str().unwrap_or_default().trim().into(),
                        primary_group: args["draftUserPrimaryGroup"]
                            .as_str()
                            .unwrap_or_default()
                            .trim()
                            .into(),
                        supplementary_groups: parse_csv_names(
                            args["draftUserExtraGroups"].as_str().unwrap_or_default(),
                        ),
                        create_home: args["draftUserCreateHome"].as_bool().unwrap_or(true),
                        move_home: args["draftUserMoveHome"].as_bool().unwrap_or(false),
                        system: args["draftUserSystem"].as_bool().unwrap_or(false),
                        password: if pw_raw.is_empty() { None } else { Some(pw_raw.to_string()) },
                    };
                    let cmd_res = if is_edit {
                        require_catalog().and_then(|cat| {
                            let orig = cat.find(&draft.name).ok_or_else(|| {
                                Error::NotFound(format!("user '{}' not found", draft.name))
                            })?;
                            let baseline = UserEditBaseline {
                                comment: args["origUserComment"].as_str().unwrap_or_default().into(),
                                home: args["origUserHome"].as_str().unwrap_or_default().trim().into(),
                                shell: args["origUserShell"].as_str().unwrap_or_default().trim().into(),
                                primary_group: args["origUserPrimaryGroup"]
                                    .as_str()
                                    .unwrap_or_default()
                                    .trim()
                                    .into(),
                                supplementary_groups: parse_csv_names(
                                    args["origUserExtraGroups"].as_str().unwrap_or_default(),
                                ),
                            };
                            let merged = merge_user_edit(orig, &baseline, &draft);
                            edit_command(orig, &merged).map_err(map_user_err)
                        })
                    } else {
                        create_command(&draft).map_err(map_user_err)
                    };
                    let mut pw_stdin = match draft.password.as_deref() {
                        Some(pw) => match chpasswd_stdin(&draft.name, pw).map_err(map_user_err) {
                            Ok(s) => Some(s),
                            Err(err) => {
                                if let Some(mut pw) = draft.password.take() {
                                    wipe_string(&mut pw);
                                }
                                return UiActionResult::new()
                                    .set("draftUserPassword", "")
                                    .toast(UiTone::Danger, error_detail(err))
                                    .to_json()
                                    .map_err(|e| Error::Internal(e.to_string()));
                            }
                        },
                        None => None,
                    };
                    if let Some(mut pw) = draft.password.take() {
                        wipe_string(&mut pw);
                    }
                    let cmd = match cmd_res {
                        Ok(c) => c,
                        Err(err) => {
                            if let Some(mut s) = pw_stdin.take() {
                                wipe_string(&mut s);
                            }
                            if is_monitor_sudo_error(&err) {
                                return Err(err);
                            }
                            return UiActionResult::new()
                                .set("draftUserPassword", "")
                                .toast(UiTone::Danger, error_detail(err))
                                .to_json()
                                .map_err(|e| Error::Internal(e.to_string()));
                        }
                    };
                    let mut account_changed = false;
                    if cmd != ":" {
                        if let Err(err) = run_root_script(&cmd) {
                            if let Some(mut s) = pw_stdin.take() {
                                wipe_string(&mut s);
                            }
                            if is_monitor_sudo_error(&err) {
                                return Err(err);
                            }
                            return UiActionResult::new()
                                .set("draftUserPassword", "")
                                .toast(UiTone::Danger, error_detail(err))
                                .to_json()
                                .map_err(|e| Error::Internal(e.to_string()));
                        }
                        account_changed = true;
                    }
                    if let Some(mut stdin_payload) = pw_stdin.take()
                        && let Err(err) = run_root_script_stdin("chpasswd", &mut stdin_payload)
                    {
                        if account_changed && !is_edit {
                            // Account was already created; do not let Monitor replay
                            // `save_user` (which would re-run `useradd`). Refresh and
                            // close the create sheet so the user can set the password
                            // from the account detail view.
                            let detail = error_detail(err);
                            let warn_msg = match lang {
                                Lang::Zh => format!("已创建账号 '{}'，但设置密码失败: {detail}", draft.name),
                                Lang::ZhTw => format!("已建立帳號 '{}'，但設定密碼失敗: {detail}", draft.name),
                                _ => format!("Created account '{}', but setting password failed: {detail}", draft.name),
                            };
                            let mut out = load_snapshot(lang).unwrap_or_else(|_| UiActionResult::new());
                            out = out
                                .set("draftUserPassword", "")
                                .close_sheet()
                                .toast(UiTone::Warning, warn_msg);
                            return out.to_json().map_err(|e| Error::Internal(e.to_string()));
                        }
                        if is_monitor_sudo_error(&err) {
                            return Err(err);
                        }
                        let detail = error_detail(err);
                        return UiActionResult::new()
                            .set("draftUserPassword", "")
                            .toast(UiTone::Danger, detail)
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    }
                    let msg = if is_edit {
                        match lang {
                            Lang::Zh => format!("已更新账号 '{}'", draft.name),
                            Lang::ZhTw => format!("已更新帳號 '{}'", draft.name),
                            _ => format!("Updated account '{}'", draft.name),
                        }
                    } else {
                        match lang {
                            Lang::Zh => format!("已创建账号 '{}'", draft.name),
                            Lang::ZhTw => format!("已建立帳號 '{}'", draft.name),
                            _ => format!("Created account '{}'", draft.name),
                        }
                    };
                    finish_after_mutation(msg, true, from_detail && is_edit, true, lang)
                }
                "delete_user" => {
                    let from_detail = args["fromDetail"].as_bool().unwrap_or(false);
                    let name = if from_detail {
                        args["detailUserName"].as_str()
                    } else {
                        args["deleteUserName"].as_str()
                    }
                    .unwrap_or_default();
                    let remove_home = args["deleteUserRemoveHome"].as_bool().unwrap_or(false);
                    let cat = require_catalog()?;
                    let user = cat
                        .find(name)
                        .ok_or_else(|| Error::NotFound(format!("user '{name}' not found")))?;
                    if let Some(refusal) = user.delete_refusal(Some(&cat.current_user)) {
                        return Err(map_user_err(refusal));
                    }
                    let cmd = delete_command(user, remove_home).map_err(map_user_err)?;
                    run_root_script(&cmd)?;
                    let msg = match lang {
                        Lang::Zh => format!("已删除账号 '{name}'"),
                        Lang::ZhTw => format!("已刪除帳號 '{name}'"),
                        _ => format!("Deleted account '{name}'"),
                    };
                    finish_after_mutation(msg, true, from_detail, false, lang)
                }
                "save_group" => {
                    let from_detail = args["fromDetail"].as_bool().unwrap_or(false);
                    let is_edit = args["draftGroupIsEdit"].as_bool().unwrap_or(false);
                    let draft = GroupDraft {
                        name: args["draftGroupName"].as_str().unwrap_or_default().trim().into(),
                        members: parse_csv_names(
                            args["draftGroupMembers"].as_str().unwrap_or_default(),
                        ),
                        system: args["draftGroupSystem"].as_bool().unwrap_or(false),
                    };
                    let cat = require_catalog()?;
                    let accounts = cat.account_names();
                    if is_edit {
                        let orig = cat.find_group(&draft.name).ok_or_else(|| {
                            Error::NotFound(format!("group '{}' not found", draft.name))
                        })?;
                        let baseline_members = parse_csv_names(
                            args["origGroupMembers"].as_str().unwrap_or_default(),
                        );
                        let merged = merge_group_edit(orig, &baseline_members, &draft);
                        let cmd =
                            group_edit_command(orig, &merged, &accounts).map_err(map_user_err)?;
                        run_root_script(&cmd)?;
                        let msg = match lang {
                            Lang::Zh => format!("已更新用户组 '{}'", draft.name),
                            Lang::ZhTw => format!("已更新群組 '{}'", draft.name),
                            _ => format!("Updated group '{}'", draft.name),
                        };
                        finish_after_mutation(msg, true, from_detail, false, lang)
                    } else {
                        let add_cmd =
                            group_add_command(&draft, &accounts).map_err(map_user_err)?;
                        run_root_script(&add_cmd)?;
                        if !draft.members.is_empty() {
                            let members_cmd =
                                group_set_members_command(&draft.name, &draft.members)
                                    .map_err(map_user_err)?;
                            if let Err(err) = run_root_script(&members_cmd) {
                                // Group was already created; switch sheet into edit mode so
                                // retrying Save applies members without failing on groupadd.
                                let base = load_snapshot(lang).unwrap_or_default();
                                let warn_msg = match lang {
                                    Lang::Zh => format!(
                                        "已创建用户组 '{}'，但设置成员失败 ({err:?})。请重试保存以应用成员。",
                                        draft.name
                                    ),
                                    Lang::ZhTw => format!(
                                        "已建立群組 '{}'，但設定成員失敗 ({err:?})。請重試儲存以套用成員。",
                                        draft.name
                                    ),
                                    _ => format!(
                                        "Created group '{}', but setting members failed ({err:?}). Retry Save to apply members.",
                                        draft.name
                                    ),
                                };
                                return base
                                    .set("draftGroupIsEdit", true)
                                    .set("origGroupMembers", "")
                                    .toast(UiTone::Warning, warn_msg)
                                    .to_json()
                                    .map_err(|e| Error::Internal(e.to_string()));
                            }
                        }
                        let msg = match lang {
                            Lang::Zh => format!("已创建用户组 '{}'", draft.name),
                            Lang::ZhTw => format!("已建立群組 '{}'", draft.name),
                            _ => format!("Created group '{}'", draft.name),
                        };
                        finish_after_mutation(msg, true, false, false, lang)
                    }
                }
                "delete_group" => {
                    let from_detail = args["fromDetail"].as_bool().unwrap_or(false);
                    let name = args["name"]
                        .as_str()
                        .filter(|s| !s.is_empty())
                        .or_else(|| args["detailGroupName"].as_str())
                        .unwrap_or_default();
                    let cat = require_catalog()?;
                    let group = cat
                        .find_group(name)
                        .ok_or_else(|| Error::NotFound(format!("group '{name}' not found")))?;
                    let cmd = group_delete_command(group).map_err(map_user_err)?;
                    run_root_script(&cmd)?;
                    let msg = match lang {
                        Lang::Zh => format!("已删除用户组 '{name}'"),
                        Lang::ZhTw => format!("已刪除群組 '{name}'"),
                        _ => format!("Deleted group '{name}'"),
                    };
                    finish_after_mutation(msg, false, from_detail, false, lang)
                }
                other => return Err(Error::InvalidArgument(format!("unknown action: {other}"))),
            };
            res.to_json().map_err(|e| Error::Internal(e.to_string()))
        }

        fn card() -> Result<String, Error> {
            let lang = crate::Lang::from_tag(&sbm::app::host::locale());
            let node = match read_catalog() {
                Ok(CatalogRead::Ok(cat)) => {
                    let regular = cat.users.iter().filter(|u| !u.is_system(cat.uid_min)).count();
                    let admins = cat.users.iter().filter(|u| u.is_admin()).count();
                    UiNode::column(
                        6.0,
                        vec![UiNode::grid(
                            3,
                            8.0,
                            vec![
                                UiNode::stat(crate::pick_zh_tw(lang, "Regular", "普通", "一般"))
                                    .value(regular.to_string())
                                    .tone(UiTone::Primary)
                                    .build(),
                                UiNode::stat(crate::pick_zh_tw(lang, "Admins", "管理员", "管理員"))
                                    .value(admins.to_string())
                                    .tone(UiTone::Warning)
                                    .build(),
                                UiNode::stat(crate::pick_zh_tw(lang, "Groups", "用户组", "群組"))
                                    .value(cat.groups.len().to_string())
                                    .tone(UiTone::Neutral)
                                    .build(),
                            ],
                        )],
                    )
                }
                Ok(CatalogRead::UnsupportedOs) => UiNode::hidden(),
                Err(e) => return Err(e),
            };
            serde_json::to_string(&node).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    export!(UsersPlugin);
}
