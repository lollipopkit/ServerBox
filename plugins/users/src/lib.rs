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
        UiItemMenuAction {
            label: pick_zh_tw(lang, "Details", "详情", "詳情").into(),
            icon: Some("visibility".into()),
            destructive: false,
            action: UiActionSpec::remote("inspect_user").with_from_row("name", "name"),
        },
        UiItemMenuAction {
            label: pick_zh_tw(lang, "Edit", "编辑", "編輯").into(),
            icon: Some("edit".into()),
            destructive: false,
            action: open_user_editor_from_row(),
        },
        UiItemMenuAction {
            label: pick_zh_tw(lang, "Delete", "删除", "刪除").into(),
            icon: Some("delete".into()),
            destructive: true,
            action: open_user_delete_from_row(),
        },
    ]
}

fn build_user_list(id: &str, items_key: &str, lang: Lang) -> UiNode {
    UiNode::ItemList {
        id: id.into(),
        items_key: items_key.into(),
        item_key: "name".into(),
        title_field: "name".into(),
        subtitle_field: Some("subtitle".into()),
        subtitle_prefix: None,
        subtitle_monospace: true,
        badge_field: Some("uidBadge".into()),
        tag_field: Some("tag".into()),
        meta_field: Some("meta".into()),
        enabled_field: None,
        toggle_action: None,
        row_action: Some(UiActionSpec::remote("inspect_user").with_from_row("name", "name")),
        menu_actions: user_menu_actions(lang),
        empty_text: None,
        empty_icon: None,
    }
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
        UiItemMenuAction {
            label: pick_zh_tw(lang, "Details", "详情", "詳情").into(),
            icon: Some("visibility".into()),
            destructive: false,
            action: UiActionSpec::remote("inspect_group").with_from_row("name", "name"),
        },
        UiItemMenuAction {
            label: pick_zh_tw(lang, "Edit", "编辑", "編輯").into(),
            icon: Some("edit".into()),
            destructive: false,
            action: open_group_editor_from_row(),
        },
        UiItemMenuAction {
            label: pick_zh_tw(lang, "Delete", "删除", "刪除").into(),
            icon: Some("delete".into()),
            destructive: true,
            action: UiActionSpec::remote("delete_group")
                .with_arg("fromDetail", false)
                .with_from_row("name", "name")
                .with_confirm(UiConfirmSpec {
                    title: pick_zh_tw(lang, "Delete group", "删除用户组", "刪除群組").into(),
                    message: pick_zh_tw(
                        lang,
                        "Remove local group `{{name}}` (GID {{gid}})?",
                        "移除本地用户组 `{{name}}` (GID {{gid}})？",
                        "移除本機群組 `{{name}}` (GID {{gid}})？",
                    ).into(),
                    confirm_label: Some(pick_zh_tw(lang, "Delete", "删除", "刪除").into()),
                    destructive: true,
                }),
        },
    ]
}

fn build_group_list(id: &str, items_key: &str, lang: Lang) -> UiNode {
    UiNode::ItemList {
        id: id.into(),
        items_key: items_key.into(),
        item_key: "name".into(),
        title_field: "name".into(),
        subtitle_field: Some("subtitle".into()),
        subtitle_prefix: None,
        subtitle_monospace: true,
        badge_field: Some("gidBadge".into()),
        tag_field: Some("tag".into()),
        meta_field: Some("meta".into()),
        enabled_field: None,
        toggle_action: None,
        row_action: Some(UiActionSpec::remote("inspect_group").with_from_row("name", "name")),
        menu_actions: group_menu_actions(lang),
        empty_text: None,
        empty_icon: None,
    }
}

/// Builds the reactive `UiSpec` matching ServerBox's native `UsersPage`,
/// `UserDetailPage`, and `GroupDetailPage`.
pub fn build_spec(lang: Lang) -> UiSpec {
    let users_section = UiNode::column(
        10.0,
        vec![
            UiNode::ChipGroup {
                id: "user_filter".into(),
                selected: vec!["all".into()],
                bind: Some("userFilter".into()),
                multi: false,
                options: vec![
                    UiOption::new("all", pick_zh_tw(lang, "All", "全部", "全部")),
                    UiOption::new("regular", pick_zh_tw(lang, "Regular", "普通", "一般")),
                    UiOption::new("system", pick_zh_tw(lang, "System", "系统", "系統")),
                    UiOption::new("disabled", pick_zh_tw(lang, "No login", "禁止登录", "禁止登入")),
                ],
                action: None,
            },
            UiNode::Cond {
                key: "visibleUsersCount".into(),
                equals: None,
                truthy: Some(false),
                then: vec![UiNode::empty(pick_zh_tw(lang, "No matching accounts", "无匹配账号", "無符合的帳號"), Some("person"))],
                otherwise: Vec::new(),
            },
            UiNode::Cond {
                key: "regularUsersCount".into(),
                equals: None,
                truthy: Some(true),
                then: vec![
                    UiNode::SectionHeader {
                        label: pick_zh_tw(lang, "Accounts", "账号", "帳號").into(),
                        count_key: Some("regularUsersCount".into()),
                    },
                    build_user_list("regular_users", "regularUsers", lang),
                ],
                otherwise: Vec::new(),
            },
            UiNode::Cond {
                key: "systemUsersCount".into(),
                equals: None,
                truthy: Some(true),
                then: vec![UiNode::Cond {
                    key: "userFilter".into(),
                    equals: Some(json!("all")),
                    truthy: None,
                    then: vec![UiNode::Expand {
                        title: pick_zh_tw(lang, "System accounts", "系统账号", "系統帳號").into(),
                        subtitle: None,
                        subtitle_key: Some("systemUsersSubtitle".into()),
                        icon: Some("shield".into()),
                        children: vec![build_user_list("system_users_exp", "systemUsers", lang)],
                    }],
                    otherwise: vec![
                        UiNode::SectionHeader {
                            label: pick_zh_tw(lang, "System accounts", "系统账号", "系統帳號").into(),
                            count_key: Some("systemUsersCount".into()),
                        },
                        build_user_list("system_users", "systemUsers", lang),
                    ],
                }],
                otherwise: Vec::new(),
            },
        ],
    );

    let groups_section = UiNode::column(
        10.0,
        vec![
            UiNode::ChipGroup {
                id: "group_filter".into(),
                selected: vec!["all".into()],
                bind: Some("groupFilter".into()),
                multi: false,
                options: vec![
                    UiOption::new("all", pick_zh_tw(lang, "All", "全部", "全部")),
                    UiOption::new("regular", pick_zh_tw(lang, "Regular", "普通", "一般")),
                    UiOption::new("system", pick_zh_tw(lang, "System", "系统", "系統")),
                ],
                action: None,
            },
            UiNode::Cond {
                key: "visibleGroupsCount".into(),
                equals: None,
                truthy: Some(false),
                then: vec![UiNode::empty(pick_zh_tw(lang, "No matching groups", "无匹配用户组", "無符合的群組"), Some("group"))],
                otherwise: Vec::new(),
            },
            UiNode::Cond {
                key: "regularGroupsCount".into(),
                equals: None,
                truthy: Some(true),
                then: vec![
                    UiNode::SectionHeader {
                        label: pick_zh_tw(lang, "Groups", "用户组", "群組").into(),
                        count_key: Some("regularGroupsCount".into()),
                    },
                    build_group_list("regular_groups", "regularGroups", lang),
                ],
                otherwise: Vec::new(),
            },
            UiNode::Cond {
                key: "systemGroupsCount".into(),
                equals: None,
                truthy: Some(true),
                then: vec![UiNode::Cond {
                    key: "groupFilter".into(),
                    equals: Some(json!("all")),
                    truthy: None,
                    then: vec![UiNode::Expand {
                        title: pick_zh_tw(lang, "System groups", "系统用户组", "系統群組").into(),
                        subtitle: None,
                        subtitle_key: Some("systemGroupsSubtitle".into()),
                        icon: Some("shield".into()),
                        children: vec![build_group_list("system_groups_exp", "systemGroups", lang)],
                    }],
                    otherwise: vec![
                        UiNode::SectionHeader {
                            label: pick_zh_tw(lang, "System groups", "系统用户组", "系統群組").into(),
                            count_key: Some("systemGroupsCount".into()),
                        },
                        build_group_list("system_groups", "systemGroups", lang),
                    ],
                }],
                otherwise: Vec::new(),
            },
        ],
    );

    let root = UiNode::column(
        10.0,
        vec![
            UiNode::Cond {
                key: "unsupported".into(),
                equals: None,
                truthy: Some(true),
                then: vec![UiNode::Empty {
                    title: pick_zh_tw(lang, "Linux only", "仅支持 Linux", "僅支援 Linux").into(),
                    subtitle: Some(pick_zh_tw(lang, "Account and group management requires a Linux host.", "账号与用户组管理需要 Linux 主机。", "帳號與群組管理需要 Linux 主機。").into()),
                    subtitle_key: None,
                    icon: Some("person".into()),
                    action_label: None,
                    action: None,
                }],
                otherwise: vec![
                    UiNode::row_between(
                        8.0,
                        vec![
                            UiNode::Badge {
                                text: String::new(),
                                text_key: Some("currentUser".into()),
                                icon: Some("person".into()),
                                tone: None,
                            },
                            UiNode::Text {
                                text: String::new(),
                                text_key: Some("summaryText".into()),
                                style: Some("caption".into()),
                                monospace: false,
                                tone: None,
                            },
                        ],
                    ),
                    UiNode::Divider,
                    UiNode::Tabs {
                        id: "subject".into(),
                        selected: "users".into(),
                        bind: Some("subject".into()),
                        options: vec![
                            UiOption::new("users", pick_zh_tw(lang, "Users", "用户", "使用者")),
                            UiOption::new("groups", pick_zh_tw(lang, "Groups", "用户组", "群組")),
                        ],
                        action: None,
                    },
                    UiNode::search_bar("search", "search", pick_zh_tw(lang, "Filter users or groups...", "筛选用户或用户组...", "篩選使用者或群組...")),
                    UiNode::Cond {
                        key: "subject".into(),
                        equals: Some(json!("users")),
                        truthy: None,
                        then: vec![users_section],
                        otherwise: vec![groups_section],
                    },
                ],
            },
        ],
    );

    let user_detail_page = UiPageSpec {
        title: pick_zh_tw(lang, "Account", "账号", "帳號").into(),
        body: UiNode::column(
            12.0,
            vec![
                UiNode::row_between(
                    8.0,
                    vec![
                        UiNode::Badge {
                            text: String::new(),
                            text_key: Some("detailUserName".into()),
                            icon: Some("person".into()),
                            tone: Some(UiTone::Primary),
                        },
                        UiNode::Text {
                            text: String::new(),
                            text_key: Some("detailUserSubtitle".into()),
                            style: Some("caption".into()),
                            monospace: false,
                            tone: None,
                        },
                    ],
                ),
                UiNode::row(
                    8.0,
                    vec![
                        UiNode::Button {
                            id: "detail_user_edit".into(),
                            label: pick_zh_tw(lang, "Edit", "编辑", "編輯").into(),
                            icon: Some("edit".into()),
                            primary: true,
                            destructive: false,
                            disabled: false,
                            disabled_key: None,
                            action: Some(UiActionSpec::remote("prepare_edit_user").with_send_keys([
                                "detailUserName",
                            ])),
                        },
                        UiNode::Cond {
                            key: "detailUserDeletable".into(),
                            equals: None,
                            truthy: Some(true),
                            then: vec![UiNode::Button {
                                id: "detail_user_delete".into(),
                                label: pick_zh_tw(lang, "Delete", "删除", "刪除").into(),
                                icon: Some("delete".into()),
                                primary: false,
                                destructive: true,
                                disabled: false,
                                disabled_key: None,
                                action: Some(
                                    UiActionSpec::open_sheet("delete_user")
                                        .with_set("fromDetail", true)
                                        .with_set("deleteUserName", "")
                                        .with_set("deleteUserRemoveHome", false),
                                ),
                            }],
                            otherwise: Vec::new(),
                        },
                    ],
                ),
                UiNode::SettingsGroup {
                    title: Some(pick_zh_tw(lang, "Account", "账号", "帳號").into()),
                    children: vec![
                        UiNode::KvRow {
                            label: "UID".into(),
                            value: String::new(),
                            value_key: Some("detailUserUid".into()),
                            monospace: true,
                        },
                        UiNode::KvRow {
                            label: pick_zh_tw(lang, "Primary group", "主用户组", "主要群組").into(),
                            value: String::new(),
                            value_key: Some("detailUserPrimaryGroup".into()),
                            monospace: true,
                        },
                        UiNode::Cond {
                            key: "detailUserExtraGroups".into(),
                            equals: None,
                            truthy: Some(true),
                            then: vec![UiNode::KvRow {
                                label: pick_zh_tw(lang, "Supplementary groups", "附加用户组", "附加群組").into(),
                                value: String::new(),
                                value_key: Some("detailUserExtraGroups".into()),
                                monospace: true,
                            }],
                            otherwise: Vec::new(),
                        },
                        UiNode::KvRow {
                            label: pick_zh_tw(lang, "Home directory", "主目录", "家目錄").into(),
                            value: String::new(),
                            value_key: Some("detailUserHome".into()),
                            monospace: true,
                        },
                        UiNode::KvRow {
                            label: pick_zh_tw(lang, "Login shell", "登录 Shell", "登入 Shell").into(),
                            value: String::new(),
                            value_key: Some("detailUserShell".into()),
                            monospace: true,
                        },
                        UiNode::Cond {
                            key: "detailUserComment".into(),
                            equals: None,
                            truthy: Some(true),
                            then: vec![UiNode::KvRow {
                                label: pick_zh_tw(lang, "Comment", "备注", "備註").into(),
                                value: String::new(),
                                value_key: Some("detailUserComment".into()),
                                monospace: false,
                            }],
                            otherwise: Vec::new(),
                        },
                    ],
                },
                UiNode::Cond {
                    key: "detailSecurityVisible".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::SettingsGroup {
                        title: Some(pick_zh_tw(lang, "Security", "安全", "安全性").into()),
                        children: vec![
                            UiNode::Cond {
                                key: "detailPasswordText".into(),
                                equals: None,
                                truthy: Some(true),
                                then: vec![UiNode::KvRow {
                                    label: pick_zh_tw(lang, "Password", "密码", "密碼").into(),
                                    value: String::new(),
                                    value_key: Some("detailPasswordText".into()),
                                    monospace: false,
                                }],
                                otherwise: Vec::new(),
                            },
                            UiNode::Cond {
                                key: "detailSshKeysText".into(),
                                equals: None,
                                truthy: Some(true),
                                then: vec![UiNode::KvRow {
                                    label: pick_zh_tw(lang, "SSH keys", "SSH 密钥", "SSH 金鑰").into(),
                                    value: String::new(),
                                    value_key: Some("detailSshKeysText".into()),
                                    monospace: true,
                                }],
                                otherwise: Vec::new(),
                            },
                            UiNode::Cond {
                                key: "detailSudoRule".into(),
                                equals: None,
                                truthy: Some(true),
                                then: vec![UiNode::KvRow {
                                    label: "Sudo".into(),
                                    value: String::new(),
                                    value_key: Some("detailSudoRule".into()),
                                    monospace: true,
                                }],
                                otherwise: Vec::new(),
                            },
                            UiNode::Cond {
                                key: "detailExpiresText".into(),
                                equals: None,
                                truthy: Some(true),
                                then: vec![UiNode::KvRow {
                                    label: pick_zh_tw(lang, "Expires", "过期时间", "到期時間").into(),
                                    value: String::new(),
                                    value_key: Some("detailExpiresText".into()),
                                    monospace: false,
                                }],
                                otherwise: Vec::new(),
                            },
                        ],
                    }],
                    otherwise: Vec::new(),
                },
                UiNode::Cond {
                    key: "detailUserIsRoot".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::Banner {
                        icon: Some("warning".into()),
                        label: pick_zh_tw(lang, "Superuser", "超级用户", "超級使用者").into(),
                        title: pick_zh_tw(
                            lang,
                            "Changes to root affect administrative access across the host.",
                            "修改 root 会影响整台主机的管理权限。",
                            "修改 root 會影響整台主機的管理權限。",
                        ).into(),
                        title_key: None,
                        trailing: None,
                        trailing_key: None,
                        monospace: false,
                        tone: Some(UiTone::Warning),
                        action: None,
                    }],
                    otherwise: Vec::new(),
                },
            ],
        ),
    };

    let group_detail_page = UiPageSpec {
        title: pick_zh_tw(lang, "Group", "用户组", "群組").into(),
        body: UiNode::column(
            12.0,
            vec![
                UiNode::row_between(
                    8.0,
                    vec![
                        UiNode::Badge {
                            text: String::new(),
                            text_key: Some("detailGroupName".into()),
                            icon: Some("group".into()),
                            tone: Some(UiTone::Primary),
                        },
                        UiNode::Text {
                            text: String::new(),
                            text_key: Some("detailGroupSubtitle".into()),
                            style: Some("caption".into()),
                            monospace: false,
                            tone: None,
                        },
                    ],
                ),
                UiNode::row(
                    8.0,
                    vec![
                        UiNode::Cond {
                            key: "detailGroupEditable".into(),
                            equals: None,
                            truthy: Some(true),
                            then: vec![UiNode::Button {
                                id: "detail_group_edit".into(),
                                label: pick_zh_tw(lang, "Edit", "编辑", "編輯").into(),
                                icon: Some("edit".into()),
                                primary: true,
                                destructive: false,
                                disabled: false,
                                disabled_key: None,
                                action: Some(
                                    UiActionSpec::remote("prepare_edit_group")
                                        .with_send_keys(["detailGroupName"]),
                                ),
                            }],
                            otherwise: Vec::new(),
                        },
                        UiNode::Cond {
                            key: "detailGroupDeletable".into(),
                            equals: None,
                            truthy: Some(true),
                            then: vec![UiNode::Button {
                                id: "detail_group_delete".into(),
                                label: pick_zh_tw(lang, "Delete", "删除", "刪除").into(),
                                icon: Some("delete".into()),
                                primary: false,
                                destructive: true,
                                disabled: false,
                                disabled_key: None,
                                action: Some(
                                    UiActionSpec::remote("delete_group")
                                        .with_arg("fromDetail", true)
                                        .with_send_keys(["detailGroupName"])
                                        .with_confirm(UiConfirmSpec {
                                            title: pick_zh_tw(lang, "Delete group", "删除用户组", "刪除群組").into(),
                                            message: pick_zh_tw(
                                                lang,
                                                "Remove local group `{{detailGroupName}}`?",
                                                "移除本地用户组 `{{detailGroupName}}`？",
                                                "移除本機群組 `{{detailGroupName}}`？",
                                            ).into(),
                                            confirm_label: Some(pick_zh_tw(lang, "Delete", "删除", "刪除").into()),
                                            destructive: true,
                                        }),
                                ),
                            }],
                            otherwise: Vec::new(),
                        },
                    ],
                ),
                UiNode::SettingsGroup {
                    title: Some(pick_zh_tw(lang, "Group", "用户组", "群組").into()),
                    children: vec![
                        UiNode::KvRow {
                            label: "GID".into(),
                            value: String::new(),
                            value_key: Some("detailGroupGid".into()),
                            monospace: true,
                        },
                        UiNode::KvRow {
                            label: pick_zh_tw(lang, "Source", "来源", "來源").into(),
                            value: String::new(),
                            value_key: Some("detailGroupSource".into()),
                            monospace: false,
                        },
                        UiNode::Cond {
                            key: "detailGroupPrimaryMembers".into(),
                            equals: None,
                            truthy: Some(true),
                            then: vec![UiNode::KvRow {
                                label: pick_zh_tw(lang, "Primary members", "主组成员", "主要成員").into(),
                                value: String::new(),
                                value_key: Some("detailGroupPrimaryMembers".into()),
                                monospace: true,
                            }],
                            otherwise: Vec::new(),
                        },
                        UiNode::KvRow {
                            label: pick_zh_tw(lang, "Members", "成员", "成員").into(),
                            value: String::new(),
                            value_key: Some("detailGroupMembers".into()),
                            monospace: true,
                        },
                    ],
                },
                UiNode::Cond {
                    key: "detailGroupIsRoot".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::Banner {
                        icon: Some("warning".into()),
                        label: pick_zh_tw(lang, "Root group", "root 用户组", "root 群組").into(),
                        title: pick_zh_tw(
                            lang,
                            "Changes to group root affect privileged permissions.",
                            "修改 root 用户组会影响特权权限。",
                            "修改 root 群組會影響特權權限。",
                        ).into(),
                        title_key: None,
                        trailing: None,
                        trailing_key: None,
                        monospace: false,
                        tone: Some(UiTone::Warning),
                        action: None,
                    }],
                    otherwise: Vec::new(),
                },
            ],
        ),
    };

    let user_editor_sheet = UiSheetSpec {
        title: pick_zh_tw(lang, "Account", "账号", "帳號").into(),
        body: UiNode::column(
            10.0,
            vec![
                UiNode::Cond {
                    key: "draftUserIsEdit".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::KvRow {
                        label: pick_zh_tw(lang, "Username", "用户名", "使用者名稱").into(),
                        value: String::new(),
                        value_key: Some("draftUserName".into()),
                        monospace: true,
                    }],
                    otherwise: vec![UiNode::Input {
                        id: "draft_user_name".into(),
                        label: Some(pick_zh_tw(lang, "Username", "用户名", "使用者名稱").into()),
                        placeholder: Some("deploy".into()),
                        value: String::new(),
                        bind: Some("draftUserName".into()),
                        obscure: false,
                    }],
                },
                UiNode::Input {
                    id: "draft_user_comment".into(),
                    label: Some(pick_zh_tw(lang, "Comment / Full name", "备注 / 全名", "備註 / 全名").into()),
                    placeholder: Some(pick_zh_tw(lang, "Optional description", "可选备注", "選填說明").into()),
                    value: String::new(),
                    bind: Some("draftUserComment".into()),
                    obscure: false,
                },
                UiNode::Input {
                    id: "draft_user_home".into(),
                    label: Some(pick_zh_tw(lang, "Home directory", "主目录", "家目錄").into()),
                    placeholder: Some("/home/deploy".into()),
                    value: String::new(),
                    bind: Some("draftUserHome".into()),
                    obscure: false,
                },
                UiNode::Input {
                    id: "draft_user_shell".into(),
                    label: Some(pick_zh_tw(lang, "Login shell", "登录 Shell", "登入 Shell").into()),
                    placeholder: Some("/bin/bash".into()),
                    value: String::new(),
                    bind: Some("draftUserShell".into()),
                    obscure: false,
                },
                UiNode::Input {
                    id: "draft_user_primary_group".into(),
                    label: Some(pick_zh_tw(lang, "Primary group", "主用户组", "主要群組").into()),
                    placeholder: Some(pick_zh_tw(lang, "Leave blank for default", "留空使用默认", "留空使用預設").into()),
                    value: String::new(),
                    bind: Some("draftUserPrimaryGroup".into()),
                    obscure: false,
                },
                UiNode::Input {
                    id: "draft_user_extra_groups".into(),
                    label: Some(pick_zh_tw(lang, "Supplementary groups (comma-separated)", "附加用户组（逗号分隔）", "附加群組（逗號分隔）").into()),
                    placeholder: Some("sudo, docker".into()),
                    value: String::new(),
                    bind: Some("draftUserExtraGroups".into()),
                    obscure: false,
                },
                UiNode::Input {
                    id: "draft_user_password".into(),
                    label: Some(pick_zh_tw(lang, "Password", "密码", "密碼").into()),
                    placeholder: Some(pick_zh_tw(lang, "Leave blank to keep unchanged", "留空保持不变", "留空保持不變").into()),
                    value: String::new(),
                    bind: Some("draftUserPassword".into()),
                    obscure: true,
                },
                UiNode::Cond {
                    key: "draftUserIsEdit".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::Switch {
                        id: "draft_user_move_home".into(),
                        label: pick_zh_tw(lang, "Move existing home directory", "移动现有主目录", "移動現有家目錄").into(),
                        subtitle: None,
                        value: false,
                        bind: Some("draftUserMoveHome".into()),
                        action: None,
                    }],
                    otherwise: vec![
                        UiNode::Switch {
                            id: "draft_user_create_home".into(),
                            label: pick_zh_tw(lang, "Create home directory", "创建主目录", "建立家目錄").into(),
                            subtitle: None,
                            value: true,
                            bind: Some("draftUserCreateHome".into()),
                            action: None,
                        },
                        UiNode::Switch {
                            id: "draft_user_system".into(),
                            label: pick_zh_tw(lang, "System account", "系统账号", "系統帳號").into(),
                            subtitle: Some(pick_zh_tw(lang, "UID below UID_MIN", "UID 小于 UID_MIN", "UID 小於 UID_MIN").into()),
                            value: false,
                            bind: Some("draftUserSystem".into()),
                            action: None,
                        },
                    ],
                },
            ],
        ),
        submit_label: Some(pick_zh_tw(lang, "Save", "保存", "儲存").into()),
        submit_action: Some(UiActionSpec::remote("save_user").with_send_keys([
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
        ])),
        destructive: false,
    };

    let delete_user_sheet = UiSheetSpec {
        title: pick_zh_tw(lang, "Delete account", "删除账号", "刪除帳號").into(),
        body: UiNode::column(
            10.0,
            vec![
                UiNode::Cond {
                    key: "fromDetail".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::KvRow {
                        label: pick_zh_tw(lang, "Account", "账号", "帳號").into(),
                        value: String::new(),
                        value_key: Some("detailUserName".into()),
                        monospace: true,
                    }],
                    otherwise: vec![UiNode::KvRow {
                        label: pick_zh_tw(lang, "Account", "账号", "帳號").into(),
                        value: String::new(),
                        value_key: Some("deleteUserName".into()),
                        monospace: true,
                    }],
                },
                UiNode::Switch {
                    id: "delete_user_remove_home".into(),
                    label: pick_zh_tw(lang, "Remove home directory and mail spool", "删除主目录和邮件队列", "刪除家目錄與郵件佇列").into(),
                    subtitle: Some(pick_zh_tw(lang, "Runs userdel -r", "执行 userdel -r", "執行 userdel -r").into()),
                    value: false,
                    bind: Some("deleteUserRemoveHome".into()),
                    action: None,
                },
            ],
        ),
        submit_label: Some(pick_zh_tw(lang, "Delete", "删除", "刪除").into()),
        submit_action: Some(UiActionSpec::remote("delete_user").with_send_keys([
            "fromDetail",
            "deleteUserName",
            "detailUserName",
            "deleteUserRemoveHome",
        ])),
        destructive: true,
    };

    let group_editor_sheet = UiSheetSpec {
        title: pick_zh_tw(lang, "Group", "用户组", "群組").into(),
        body: UiNode::column(
            10.0,
            vec![
                UiNode::Cond {
                    key: "draftGroupIsEdit".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::KvRow {
                        label: pick_zh_tw(lang, "Group name", "用户组名", "群組名稱").into(),
                        value: String::new(),
                        value_key: Some("draftGroupName".into()),
                        monospace: true,
                    }],
                    otherwise: vec![
                        UiNode::Input {
                            id: "draft_group_name".into(),
                            label: Some(pick_zh_tw(lang, "Group name", "用户组名", "群組名稱").into()),
                            placeholder: Some("devs".into()),
                            value: String::new(),
                            bind: Some("draftGroupName".into()),
                            obscure: false,
                        },
                        UiNode::Switch {
                            id: "draft_group_system".into(),
                            label: pick_zh_tw(lang, "System group", "系统用户组", "系統群組").into(),
                            subtitle: Some(pick_zh_tw(lang, "GID below GID_MIN", "GID 小于 GID_MIN", "GID 小於 GID_MIN").into()),
                            value: false,
                            bind: Some("draftGroupSystem".into()),
                            action: None,
                        },
                    ],
                },
                UiNode::Input {
                    id: "draft_group_members".into(),
                    label: Some(pick_zh_tw(lang, "Members (comma-separated)", "成员（逗号分隔）", "成員（逗號分隔）").into()),
                    placeholder: Some("alice, bob".into()),
                    value: String::new(),
                    bind: Some("draftGroupMembers".into()),
                    obscure: false,
                },
            ],
        ),
        submit_label: Some(pick_zh_tw(lang, "Save", "保存", "儲存").into()),
        submit_action: Some(UiActionSpec::remote("save_group").with_send_keys([
            "fromDetail",
            "draftGroupIsEdit",
            "draftGroupName",
            "draftGroupMembers",
            "draftGroupSystem",
            "origGroupMembers",
        ])),
        destructive: false,
    };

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
        .derived(UiDerived {
            id: "searchedUsers".into(),
            source: "users".into(),
            ops: vec![UiDerivedOp::Search {
                query_key: "search".into(),
                fields: vec![
                    "name".into(),
                    "uidBadge".into(),
                    "comment".into(),
                    "home".into(),
                    "shell".into(),
                    "extraGroupsCsv".into(),
                ],
            }],
        })
        .derived(UiDerived {
            id: "visibleUsers".into(),
            source: "searchedUsers".into(),
            ops: vec![UiDerivedOp::FilterEq {
                field: "filterBucket".into(),
                value: None,
                value_key: Some("userFilter".into()),
                ignore_values: vec!["all".into(), "disabled".into()],
            }, UiDerivedOp::FilterEq {
                field: "loginBucket".into(),
                value: None,
                value_key: Some("userFilter".into()),
                ignore_values: vec!["all".into(), "regular".into(), "system".into()],
            }],
        })
        .derived(UiDerived {
            id: "regularUsers".into(),
            source: "visibleUsers".into(),
            ops: vec![UiDerivedOp::FilterEq {
                field: "filterBucket".into(),
                value: Some("regular".into()),
                value_key: None,
                ignore_values: Vec::new(),
            }],
        })
        .derived(UiDerived {
            id: "systemUsers".into(),
            source: "visibleUsers".into(),
            ops: vec![UiDerivedOp::FilterEq {
                field: "filterBucket".into(),
                value: Some("system".into()),
                value_key: None,
                ignore_values: Vec::new(),
            }],
        })
        .derived(UiDerived {
            id: "visibleUsersCount".into(),
            source: "visibleUsers".into(),
            ops: vec![UiDerivedOp::Count],
        })
        .derived(UiDerived {
            id: "regularUsersCount".into(),
            source: "regularUsers".into(),
            ops: vec![UiDerivedOp::Count],
        })
        .derived(UiDerived {
            id: "systemUsersCount".into(),
            source: "systemUsers".into(),
            ops: vec![UiDerivedOp::Count],
        })
        .derived(UiDerived {
            id: "searchedGroups".into(),
            source: "groups".into(),
            ops: vec![UiDerivedOp::Search {
                query_key: "search".into(),
                fields: vec![
                    "name".into(),
                    "gidBadge".into(),
                    "membersCsv".into(),
                    "primaryMembersCsv".into(),
                ],
            }],
        })
        .derived(UiDerived {
            id: "visibleGroups".into(),
            source: "searchedGroups".into(),
            ops: vec![UiDerivedOp::FilterEq {
                field: "filterBucket".into(),
                value: None,
                value_key: Some("groupFilter".into()),
                ignore_values: vec!["all".into()],
            }],
        })
        .derived(UiDerived {
            id: "regularGroups".into(),
            source: "visibleGroups".into(),
            ops: vec![UiDerivedOp::FilterEq {
                field: "filterBucket".into(),
                value: Some("regular".into()),
                value_key: None,
                ignore_values: Vec::new(),
            }],
        })
        .derived(UiDerived {
            id: "systemGroups".into(),
            source: "visibleGroups".into(),
            ops: vec![UiDerivedOp::FilterEq {
                field: "filterBucket".into(),
                value: Some("system".into()),
                value_key: None,
                ignore_values: Vec::new(),
            }],
        })
        .derived(UiDerived {
            id: "visibleGroupsCount".into(),
            source: "visibleGroups".into(),
            ops: vec![UiDerivedOp::Count],
        })
        .derived(UiDerived {
            id: "regularGroupsCount".into(),
            source: "regularGroups".into(),
            ops: vec![UiDerivedOp::Count],
        })
        .derived(UiDerived {
            id: "systemGroupsCount".into(),
            source: "systemGroups".into(),
            ops: vec![UiDerivedOp::Count],
        })
        .page("user_detail", user_detail_page)
        .page("group_detail", group_detail_page)
        .sheet("user_editor", user_editor_sheet)
        .sheet("delete_user", delete_user_sheet)
        .sheet("group_editor", group_editor_sheet)
        .header_action(UiHeaderAction {
            id: "add_group".into(),
            label: pick_zh_tw(lang, "Add group", "添加用户组", "新增群組").into(),
            icon: "group_add".into(),
            action: UiActionSpec::open_sheet("group_editor")
                .with_set("fromDetail", false)
                .with_set("draftGroupIsEdit", false)
                .with_set("draftGroupName", "")
                .with_set("draftGroupMembers", "")
                .with_set("draftGroupSystem", false),
        })
        .fab(UiFabSpec {
            label: pick_zh_tw(lang, "Add user", "添加用户", "新增使用者").into(),
            icon: "person_add".into(),
            action: UiActionSpec::open_sheet("user_editor")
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
        })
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
        GroupDraft, LIST_SCRIPT, PasswordState, SystemGroup, SystemUser, UserCatalog, UserDraft,
        UserEditBaseline, UserError, chpasswd_stdin, create_command, delete_command, detail_script,
        edit_command, format_days_ymd, group_add_command, group_delete_command, group_edit_command,
        group_set_members_command, merge_group_edit, merge_user_edit, parse_csv_names,
        parse_detail, parse_list,
    };
    use exports::serverbox::users::api::Guest as ApiGuest;
    use exports::sbm::app::ui::Guest as UiGuest;
    use sbm::app::{root, shell};
    use sbm::app::types::Error;
    use sbm_plugin_sdk::i18n::{Lang, pick_zh_tw};
    use sbm_plugin_sdk::secret::{wipe_bytes, wipe_string};
    use sbm_plugin_sdk::{UiActionResult, UiEffect, UiNode, UiTone};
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
            out = out.effect(UiEffect::PopPage);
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
            Lang::Zh => format!("{sys_users} 个账号低于 UID {}", cat.uid_min),
            Lang::ZhTw => format!("{sys_users} 個帳號低於 UID {}", cat.uid_min),
            _ => format!("{sys_users} accounts below UID {}", cat.uid_min),
        };
        let sys_groups_sub = match lang {
            Lang::Zh => format!("{sys_groups} 个用户组低于 GID {}", cat.gid_min),
            Lang::ZhTw => format!("{sys_groups} 個群組低於 GID {}", cat.gid_min),
            _ => format!("{sys_groups} groups below GID {}", cat.gid_min),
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
                    out.effect(UiEffect::PushPage { page: "user_detail".into() })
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
                        .effect(UiEffect::PushPage { page: "group_detail".into() })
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
                        .effect(UiEffect::OpenSheet { sheet: "user_editor".into() })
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
                        .effect(UiEffect::OpenSheet { sheet: "group_editor".into() })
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
                    if let Some(mut stdin_payload) = pw_stdin.take() {
                        if let Err(err) = run_root_script_stdin("chpasswd", &mut stdin_payload) {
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
                        vec![UiNode::Grid {
                            columns: 3,
                            spacing: Some(8.0),
                            children: vec![
                                UiNode::Stat {
                                    label: crate::pick_zh_tw(lang, "Regular", "普通", "一般").into(),
                                    value: regular.to_string(),
                                    value_key: None,
                                    delta: None,
                                    delta_key: None,
                                    tone: Some(UiTone::Primary),
                                },
                                UiNode::Stat {
                                    label: crate::pick_zh_tw(lang, "Admins", "管理员", "管理員").into(),
                                    value: admins.to_string(),
                                    value_key: None,
                                    delta: None,
                                    delta_key: None,
                                    tone: Some(UiTone::Warning),
                                },
                                UiNode::Stat {
                                    label: crate::pick_zh_tw(lang, "Groups", "用户组", "群組").into(),
                                    value: cat.groups.len().to_string(),
                                    value_key: None,
                                    delta: None,
                                    delta_key: None,
                                    tone: Some(UiTone::Neutral),
                                },
                            ],
                        }],
                    )
                }
                Ok(CatalogRead::UnsupportedOs) => UiNode::Hidden,
                Err(e) => return Err(e),
            };
            serde_json::to_string(&node).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    export!(UsersPlugin);
}
