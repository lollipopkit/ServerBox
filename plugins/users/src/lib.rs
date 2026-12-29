//! Standalone `serverbox.users` plugin for ServerBox App & Monitor.
//!
//! Zero host crate dependencies (`sbm_parser` is NOT imported): Linux passwd,
//! group, shadow, authorized_keys, and sudoers parsing plus useradd/usermod/
//! userdel/groupadd/gpasswd/groupdel command building live entirely inside this
//! `wasm32-wasip2` plugin.

mod l10n {
    sbm_plugin_sdk::define_l10n!("l10n.toml");
}
pub mod model;

use l10n::L10n;
use model::UserError;
use sbm_plugin_sdk::{
    UiActionSpec, UiConfirmSpec, UiDerived, UiDerivedOp, UiFabSpec, UiHeaderAction,
    UiItemMenuAction, UiNode, UiOption, UiPageSpec, UiSheetSpec, UiSpec, UiTone,
    i18n::Lang,
};
use serde_json::json;

pub fn localized_user_error(err: UserError, lang: Lang) -> &'static str {
    let t = L10n(lang);
    match err {
        UserError::UnsupportedOs => t.err_unsupported_os(),
        UserError::InvalidName => t.err_invalid_name(),
        UserError::LineBreak => t.err_line_break(),
        UserError::ColonInField => t.err_colon_in_field(),
        UserError::InvalidPrimaryGroup => t.err_invalid_primary_group(),
        UserError::InvalidSupplementaryGroup => t.err_invalid_supplementary_group(),
        UserError::PasswordLineBreak => t.err_password_line_break(),
        UserError::Renaming => t.err_renaming(),
        UserError::RootNotDeletable => t.err_root_not_deletable(),
        UserError::CurrentUserNotDeletable => t.err_current_user_not_deletable(),
        UserError::CurrentUserUnknown => t.err_current_user_unknown(),
        UserError::UnknownMember => t.err_unknown_member(),
        UserError::RootGroupNotDeletable => t.err_root_group_not_deletable(),
        UserError::GroupInUse => t.err_group_in_use(),
        UserError::GroupNotLocal => t.err_group_not_local(),
    }
}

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
    let c = L10n(lang).common();
    vec![
        UiItemMenuAction::new(
            c.details(),
            UiActionSpec::remote("inspect_user").with_from_row("name", "name"),
        )
        .icon("visibility"),
        UiItemMenuAction::new(c.edit(), open_user_editor_from_row()).icon("edit"),
        UiItemMenuAction::new(c.delete(), open_user_delete_from_row())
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
    let t = L10n(lang);
    let c = t.common();
    vec![
        UiItemMenuAction::new(
            c.details(),
            UiActionSpec::remote("inspect_group").with_from_row("name", "name"),
        )
        .icon("visibility"),
        UiItemMenuAction::new(c.edit(), open_group_editor_from_row()).icon("edit"),
        UiItemMenuAction::new(
            c.delete(),
            UiActionSpec::remote("delete_group")
                .with_arg("fromDetail", false)
                .with_from_row("name", "name")
                .with_confirm(
                    UiConfirmSpec::new(
                        t.confirm_delete_group_title(),
                        t.confirm_delete_group_gid_body("{{name}}", "{{gid}}"),
                    )
                    .confirm_label(c.delete())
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
    let t = L10n(lang);
    let c = t.common();

    let users_section = UiNode::column(
        10.0,
        vec![
            UiNode::chip_group(
                "user_filter",
                vec![
                    UiOption::new("all", c.all()),
                    UiOption::new("regular", t.regular()),
                    UiOption::new("system", c.system()),
                    UiOption::new("disabled", t.no_login()),
                ],
            )
            .selected(["all"])
            .bind("userFilter")
            .build(),
            UiNode::cond("visibleUsersCount")
                .truthy(false)
                .then(vec![UiNode::empty(t.no_matching_accounts(), Some("person"))])
                .build(),
            UiNode::cond("regularUsersCount")
                .truthy(true)
                .then(vec![
                    UiNode::section_header_bound(t.accounts(), "regularUsersCount"),
                    build_user_list("regular_users", "regularUsers", lang),
                ])
                .build(),
            UiNode::cond("systemUsersCount")
                .truthy(true)
                .then(vec![UiNode::cond("userFilter")
                    .equals(json!("all"))
                    .then(vec![UiNode::expand(
                        t.system_accounts(),
                        vec![build_user_list("system_users_exp", "systemUsers", lang)],
                    )
                    .subtitle_key("systemUsersSubtitle")
                    .icon("shield")
                    .build()])
                    .otherwise(vec![
                        UiNode::section_header_bound(t.system_accounts(), "systemUsersCount"),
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
                    UiOption::new("all", c.all()),
                    UiOption::new("regular", t.regular()),
                    UiOption::new("system", c.system()),
                ],
            )
            .selected(["all"])
            .bind("groupFilter")
            .build(),
            UiNode::cond("visibleGroupsCount")
                .truthy(false)
                .then(vec![UiNode::empty(t.no_matching_groups(), Some("group"))])
                .build(),
            UiNode::cond("regularGroupsCount")
                .truthy(true)
                .then(vec![
                    UiNode::section_header_bound(t.groups(), "regularGroupsCount"),
                    build_group_list("regular_groups", "regularGroups", lang),
                ])
                .build(),
            UiNode::cond("systemGroupsCount")
                .truthy(true)
                .then(vec![UiNode::cond("groupFilter")
                    .equals(json!("all"))
                    .then(vec![UiNode::expand(
                        t.system_groups(),
                        vec![build_group_list("system_groups_exp", "systemGroups", lang)],
                    )
                    .subtitle_key("systemGroupsSubtitle")
                    .icon("shield")
                    .build()])
                    .otherwise(vec![
                        UiNode::section_header_bound(t.system_groups(), "systemGroupsCount"),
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
                .then(vec![UiNode::empty_builder(t.linux_only())
                    .subtitle(t.linux_only_subtitle())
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
                            UiOption::new("users", t.users()),
                            UiOption::new("groups", t.groups()),
                        ],
                    )
                    .selected("users")
                    .bind("subject")
                    .build(),
                    UiNode::search_bar("search", "search", t.filter_placeholder()),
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
        t.account(),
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
                        UiNode::button("detail_user_edit", c.edit())
                            .icon("edit")
                            .primary(true)
                            .action(
                                UiActionSpec::remote("prepare_edit_user")
                                    .with_send_keys(["detailUserName"]),
                            )
                            .build(),
                        UiNode::cond("detailUserDeletable")
                            .truthy(true)
                            .then(vec![UiNode::button("detail_user_delete", c.delete())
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
                    Some(t.account()),
                    vec![
                        UiNode::kv_bound("UID", "detailUserUid", true),
                        UiNode::kv_bound(t.primary_group(), "detailUserPrimaryGroup", true),
                        UiNode::cond("detailUserExtraGroups")
                            .truthy(true)
                            .then(vec![UiNode::kv_bound(
                                t.supplementary_groups(),
                                "detailUserExtraGroups",
                                true,
                            )])
                            .build(),
                        UiNode::kv_bound(t.home_directory(), "detailUserHome", true),
                        UiNode::kv_bound(t.login_shell(), "detailUserShell", true),
                        UiNode::cond("detailUserComment")
                            .truthy(true)
                            .then(vec![UiNode::kv_bound(
                                c.comment(),
                                "detailUserComment",
                                false,
                            )])
                            .build(),
                    ],
                ),
                UiNode::cond("detailSecurityVisible")
                    .truthy(true)
                    .then(vec![UiNode::settings_group(
                        Some(t.security()),
                        vec![
                            UiNode::cond("detailPasswordText")
                                .truthy(true)
                                .then(vec![UiNode::kv_bound(
                                    t.password(),
                                    "detailPasswordText",
                                    false,
                                )])
                                .build(),
                            UiNode::cond("detailSshKeysText")
                                .truthy(true)
                                .then(vec![UiNode::kv_bound(
                                    t.ssh_keys(),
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
                                    t.expires(),
                                    "detailExpiresText",
                                    false,
                                )])
                                .build(),
                        ],
                    )])
                    .build(),
                UiNode::cond("detailUserIsRoot")
                    .truthy(true)
                    .then(vec![UiNode::banner(t.superuser())
                        .icon("warning")
                        .title(t.root_user_warning())
                        .tone(UiTone::Warning)
                        .build()])
                    .build(),
            ],
        ),
    );

    let group_detail_page = UiPageSpec::new(
        t.group(),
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
                            .then(vec![UiNode::button("detail_group_edit", c.edit())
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
                            .then(vec![UiNode::button("detail_group_delete", c.delete())
                                .icon("delete")
                                .destructive(true)
                                .action(
                                    UiActionSpec::remote("delete_group")
                                        .with_arg("fromDetail", true)
                                        .with_send_keys(["detailGroupName"])
                                        .with_confirm(
                                            UiConfirmSpec::new(
                                                t.confirm_delete_group_title(),
                                                t.confirm_delete_group_body("{{detailGroupName}}"),
                                            )
                                            .confirm_label(c.delete())
                                            .destructive(true),
                                        ),
                                )
                                .build()])
                            .build(),
                    ],
                ),
                UiNode::settings_group(
                    Some(t.group()),
                    vec![
                        UiNode::kv_bound("GID", "detailGroupGid", true),
                        UiNode::kv_bound(t.source(), "detailGroupSource", false),
                        UiNode::cond("detailGroupPrimaryMembers")
                            .truthy(true)
                            .then(vec![UiNode::kv_bound(
                                t.primary_members(),
                                "detailGroupPrimaryMembers",
                                true,
                            )])
                            .build(),
                        UiNode::kv_bound(t.members(), "detailGroupMembers", true),
                    ],
                ),
                UiNode::cond("detailGroupIsRoot")
                    .truthy(true)
                    .then(vec![UiNode::banner(t.root_group())
                        .icon("warning")
                        .title(t.root_group_warning())
                        .tone(UiTone::Warning)
                        .build()])
                    .build(),
            ],
        ),
    );

    let user_editor_sheet = UiSheetSpec::new(
        t.account(),
        UiNode::column(
            10.0,
            vec![
                UiNode::cond("draftUserIsEdit")
                    .truthy(true)
                    .then(vec![UiNode::kv_bound(t.username(), "draftUserName", true)])
                    .otherwise(vec![UiNode::input("draft_user_name")
                        .label(t.username())
                        .placeholder("deploy")
                        .bind("draftUserName")
                        .build()])
                    .build(),
                UiNode::input("draft_user_comment")
                    .label(t.comment_full_name())
                    .placeholder(t.optional_description())
                    .bind("draftUserComment")
                    .build(),
                UiNode::input("draft_user_home")
                    .label(t.home_directory())
                    .placeholder("/home/deploy")
                    .bind("draftUserHome")
                    .build(),
                UiNode::input("draft_user_shell")
                    .label(t.login_shell())
                    .placeholder("/bin/bash")
                    .bind("draftUserShell")
                    .build(),
                UiNode::input("draft_user_primary_group")
                    .label(t.primary_group())
                    .placeholder(t.leave_blank_default())
                    .bind("draftUserPrimaryGroup")
                    .build(),
                UiNode::input("draft_user_extra_groups")
                    .label(t.supplementary_groups_csv())
                    .placeholder("sudo, docker")
                    .bind("draftUserExtraGroups")
                    .build(),
                UiNode::input("draft_user_password")
                    .label(t.password())
                    .placeholder(t.leave_blank_unchanged())
                    .bind("draftUserPassword")
                    .obscure(true)
                    .build(),
                UiNode::cond("draftUserIsEdit")
                    .truthy(true)
                    .then(vec![UiNode::switch(
                        "draft_user_move_home",
                        t.move_home_directory(),
                    )
                    .bind("draftUserMoveHome")
                    .build()])
                    .otherwise(vec![
                        UiNode::switch("draft_user_create_home", t.create_home_directory())
                            .value(true)
                            .bind("draftUserCreateHome")
                            .build(),
                        UiNode::switch("draft_user_system", t.system_account())
                            .subtitle(t.uid_below_min())
                            .bind("draftUserSystem")
                            .build(),
                    ])
                    .build(),
            ],
        ),
    )
    .submit(
        c.save(),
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
        t.delete_account(),
        UiNode::column(
            10.0,
            vec![
                UiNode::cond("fromDetail")
                    .truthy(true)
                    .then(vec![UiNode::kv_bound(t.account(), "detailUserName", true)])
                    .otherwise(vec![UiNode::kv_bound(t.account(), "deleteUserName", true)])
                    .build(),
                UiNode::switch("delete_user_remove_home", t.remove_home_and_mail())
                    .subtitle(t.runs_userdel_r())
                    .bind("deleteUserRemoveHome")
                    .build(),
            ],
        ),
    )
    .submit(
        c.delete(),
        UiActionSpec::remote("delete_user").with_send_keys([
            "fromDetail",
            "deleteUserName",
            "detailUserName",
            "deleteUserRemoveHome",
        ]),
    )
    .destructive(true);

    let group_editor_sheet = UiSheetSpec::new(
        t.group(),
        UiNode::column(
            10.0,
            vec![
                UiNode::cond("draftGroupIsEdit")
                    .truthy(true)
                    .then(vec![UiNode::kv_bound(
                        t.group_name(),
                        "draftGroupName",
                        true,
                    )])
                    .otherwise(vec![
                        UiNode::input("draft_group_name")
                            .label(t.group_name())
                            .placeholder("devs")
                            .bind("draftGroupName")
                            .build(),
                        UiNode::switch("draft_group_system", t.system_group())
                            .subtitle(t.gid_below_min())
                            .bind("draftGroupSystem")
                            .build(),
                    ])
                    .build(),
                UiNode::input("draft_group_members")
                    .label(t.members_csv())
                    .placeholder("alice, bob")
                    .bind("draftGroupMembers")
                    .build(),
            ],
        ),
    )
    .submit(
        c.save(),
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
            t.add_group(),
            "group_add",
            UiActionSpec::open_sheet("group_editor")
                .with_set("fromDetail", false)
                .with_set("draftGroupIsEdit", false)
                .with_set("draftGroupName", "")
                .with_set("draftGroupMembers", "")
                .with_set("draftGroupSystem", false),
        ))
        .fab(UiFabSpec::new(
            t.add_user(),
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
        assert!(json.contains("Remove local group `{{name}}` (GID {{gid}})?"));
        assert!(json.contains("Remove local group `{{detailGroupName}}`?"));
        assert!(build_spec(Lang::Zh).to_json().unwrap().contains("系统账号"));
        assert!(build_spec(Lang::Ja).to_json().unwrap().contains("システムアカウント"));
        assert_eq!(localized_user_error(UserError::RootNotDeletable, Lang::Ja), "root アカウントは削除できません。");
    }
}

#[cfg(target_arch = "wasm32")]
mod guest {
    wit_bindgen::generate!({
        path: ["../../crates/sbm_app_runtime/wit", "wit"],
        world: "serverbox:users/users",
        generate_all,
    });

    use crate::l10n::L10n;
    use crate::model::{
        GroupDraft, LIST_SCRIPT, NOBODY_ID, PasswordState, SystemGroup, SystemUser, UserCatalog,
        UserDraft, UserEditBaseline, UserError, chpasswd_stdin, create_command, delete_command,
        detail_script, edit_command, format_days_ymd, group_add_command, group_delete_command,
        group_edit_command, group_set_members_command, merge_group_edit, merge_user_edit,
        parse_csv_names, parse_detail, parse_list,
    };
    use crate::{build_spec, localized_user_error};
    use exports::serverbox::users::api::Guest as ApiGuest;
    use exports::sbm::app::ui::Guest as UiGuest;
    use sbm::app::{root, shell};
    use sbm::app::types::Error;
    use sbm_plugin_sdk::i18n::Lang;
    use sbm_plugin_sdk::secret::{wipe_bytes, wipe_string};
    use sbm_plugin_sdk::{UiActionResult, UiNode, UiTone};
    use serde_json::{Value, json};

    struct UsersPlugin;

    fn is_monitor_sudo_error(err: &Error) -> bool {
        matches!(err, Error::PermissionDenied(m) if sbm_plugin_sdk::is_monitor_sudo_denied(m))
    }

    fn map_user_err(err: UserError, lang: Lang) -> Error {
        let msg = localized_user_error(err, lang).to_string();
        match err {
            UserError::UnsupportedOs => Error::Unavailable(msg),
            UserError::CurrentUserUnknown => Error::Internal(msg),
            _ => Error::InvalidArgument(msg),
        }
    }

    enum CatalogRead {
        Ok(UserCatalog),
        UnsupportedOs,
    }

    fn read_catalog(lang: Lang) -> Result<CatalogRead, Error> {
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
            Err(e) => Err(map_user_err(e, lang)),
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
                L10n(lang).toast_refresh_failed(&success_msg, format!("{err:?}")),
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

    fn require_catalog(lang: Lang) -> Result<UserCatalog, Error> {
        match read_catalog(lang)? {
            CatalogRead::Ok(cat) => Ok(cat),
            CatalogRead::UnsupportedOs => Err(map_user_err(UserError::UnsupportedOs, lang)),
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
        let t = L10n(lang);
        let is_system = user.is_system(uid_min);
        let disabled = user.login_disabled();
        let tag = if user.is_root() {
            "Root"
        } else if user.is_admin() {
            t.admin()
        } else if disabled {
            t.no_login()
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
        let t = L10n(lang);
        let is_system = group.is_system(gid_min);
        let members_csv = group.members.join(", ");
        let primary_csv = group.primary_members.join(", ");
        let subtitle = if group.members.is_empty() {
            t.no_supplementary_members().to_string()
        } else {
            group.members.join(", ")
        };
        let meta = if group.primary_members.is_empty() {
            String::new()
        } else {
            let joined = group.primary_members.join(", ");
            t.primary_members_inline(&joined)
        };
        let tag = if group.is_root() {
            "Root"
        } else if !group.local {
            t.external()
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
        let t = L10n(lang);
        let user_rows: Vec<Value> = cat.users.iter().map(|u| user_row(u, cat.uid_min, lang)).collect();
        let group_rows: Vec<Value> = cat.groups.iter().map(|g| group_row(g, cat.gid_min, lang)).collect();
        let sys_users = cat.users.iter().filter(|u| u.is_system(cat.uid_min)).count();
        let sys_groups = cat.groups.iter().filter(|g| g.is_system(cat.gid_min)).count();
        let reg_users = cat.users.len().saturating_sub(sys_users);

        let summary_text = t.summary_counts(reg_users, cat.users.len(), cat.groups.len());
        let sys_users_sub = t.system_users_subtitle(sys_users, cat.uid_min, NOBODY_ID);
        let sys_groups_sub = t.system_groups_subtitle(sys_groups, cat.gid_min, NOBODY_ID);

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
        match read_catalog(lang)? {
            CatalogRead::Ok(cat) => Ok(build_snapshot(&cat, lang)),
            CatalogRead::UnsupportedOs => Ok(UiActionResult::new().set("unsupported", true)),
        }
    }

    fn password_text(state: PasswordState, changed_days: Option<i64>, lang: Lang) -> String {
        let t = L10n(lang);
        let label = match state {
            PasswordState::Set => t.password_set(),
            PasswordState::Locked => t.password_locked(),
            PasswordState::None => t.password_none(),
        };
        match changed_days {
            Some(days) => t.password_changed_on(label, format_days_ymd(days)),
            None => label.to_string(),
        }
    }

    impl ApiGuest for UsersPlugin {
        fn list_catalog() -> Result<String, Error> {
            let cat = require_catalog(Lang::En)?;
            serde_json::to_string(&cat).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    impl UiGuest for UsersPlugin {
        fn spec() -> Result<String, Error> {
            build_spec(Lang::from_tag(&sbm::app::host::locale()))
                .to_json()
                .map_err(|e| Error::Internal(e.to_string()))
        }

        fn action(action_id: String, payload: String) -> Result<String, Error> {
            let lang = Lang::from_tag(&sbm::app::host::locale());
            let t = L10n(lang);
            let c = t.common();
            let args: Value = serde_json::from_str(&payload).unwrap_or_else(|_| json!({}));
            let res = match action_id.as_str() {
                "load" => load_snapshot(lang)?,
                "inspect_user" => {
                    let name = args["name"].as_str().unwrap_or_default();
                    let cat = require_catalog(lang)?;
                    let user = cat
                        .find(name)
                        .ok_or_else(|| Error::NotFound(format!("user '{name}' not found")))?;
                    let script = detail_script(user).map_err(|e| map_user_err(e, lang))?;
                    let detail = shell::exec(&script, None)
                        .ok()
                        .map(|o| parse_detail(&String::from_utf8_lossy(&o.stdout), &user.name));

                    let mut sub = Vec::new();
                    if user.is_root() {
                        sub.push(t.superuser());
                    } else if user.is_system(cat.uid_min) {
                        sub.push(c.system());
                    }
                    sub.push(if user.login_disabled() {
                        t.no_login()
                    } else {
                        t.login_enabled()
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
                            t.never().to_string()
                        } else if d.expires_days == Some(0) {
                            t.expired_epoch().to_string()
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
                    let cat = require_catalog(lang)?;
                    let group = cat
                        .find_group(name)
                        .ok_or_else(|| Error::NotFound(format!("group '{name}' not found")))?;
                    let mut sub = Vec::new();
                    if group.is_system(cat.gid_min) && !group.is_root() {
                        sub.push(c.system().to_string());
                    }
                    sub.push(format!("GID {}", group.gid));

                    UiActionResult::new()
                        .set("detailGroupName", group.name.clone())
                        .set("detailGroupSubtitle", sub.join(" · "))
                        .set("detailGroupGid", group.gid.to_string())
                        .set(
                            "detailGroupSource",
                            if group.local {
                                t.source_local()
                            } else {
                                t.source_external_nss()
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
                    let cat = require_catalog(lang)?;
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
                    let cat = require_catalog(lang)?;
                    let group = cat
                        .find_group(name)
                        .ok_or_else(|| Error::NotFound(format!("group '{name}' not found")))?;
                    if !group.local {
                        return Err(map_user_err(UserError::GroupNotLocal, lang));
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
                        require_catalog(lang).and_then(|cat| {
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
                            edit_command(orig, &merged).map_err(|e| map_user_err(e, lang))
                        })
                    } else {
                        create_command(&draft).map_err(|e| map_user_err(e, lang))
                    };
                    let mut pw_stdin = match draft.password.as_deref() {
                        Some(pw) => match chpasswd_stdin(&draft.name, pw)
                            .map_err(|e| map_user_err(e, lang))
                        {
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
                            let warn_msg =
                                t.toast_created_user_password_failed(&draft.name, &detail);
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
                        t.toast_updated_user(&draft.name)
                    } else {
                        t.toast_created_user(&draft.name)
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
                    let cat = require_catalog(lang)?;
                    let user = cat
                        .find(name)
                        .ok_or_else(|| Error::NotFound(format!("user '{name}' not found")))?;
                    if let Some(refusal) = user.delete_refusal(Some(&cat.current_user)) {
                        return Err(map_user_err(refusal, lang));
                    }
                    let cmd = delete_command(user, remove_home).map_err(|e| map_user_err(e, lang))?;
                    run_root_script(&cmd)?;
                    let msg = t.toast_deleted_user(name);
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
                    let cat = require_catalog(lang)?;
                    let accounts = cat.account_names();
                    if is_edit {
                        let orig = cat.find_group(&draft.name).ok_or_else(|| {
                            Error::NotFound(format!("group '{}' not found", draft.name))
                        })?;
                        let baseline_members = parse_csv_names(
                            args["origGroupMembers"].as_str().unwrap_or_default(),
                        );
                        let merged = merge_group_edit(orig, &baseline_members, &draft);
                        let cmd = group_edit_command(orig, &merged, &accounts)
                            .map_err(|e| map_user_err(e, lang))?;
                        run_root_script(&cmd)?;
                        let msg = t.toast_updated_group(&draft.name);
                        finish_after_mutation(msg, true, from_detail, false, lang)
                    } else {
                        let add_cmd = group_add_command(&draft, &accounts)
                            .map_err(|e| map_user_err(e, lang))?;
                        run_root_script(&add_cmd)?;
                        if !draft.members.is_empty() {
                            let members_cmd = group_set_members_command(&draft.name, &draft.members)
                                .map_err(|e| map_user_err(e, lang))?;
                            if let Err(err) = run_root_script(&members_cmd) {
                                // Group was already created; switch sheet into edit mode so
                                // retrying Save applies members without failing on groupadd.
                                let base = load_snapshot(lang).unwrap_or_default();
                                let warn_msg = t.toast_created_group_members_failed(
                                    &draft.name,
                                    format!("{err:?}"),
                                );
                                return base
                                    .set("draftGroupIsEdit", true)
                                    .set("origGroupMembers", "")
                                    .toast(UiTone::Warning, warn_msg)
                                    .to_json()
                                    .map_err(|e| Error::Internal(e.to_string()));
                            }
                        }
                        let msg = t.toast_created_group(&draft.name);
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
                    let cat = require_catalog(lang)?;
                    let group = cat
                        .find_group(name)
                        .ok_or_else(|| Error::NotFound(format!("group '{name}' not found")))?;
                    let cmd = group_delete_command(group).map_err(|e| map_user_err(e, lang))?;
                    run_root_script(&cmd)?;
                    let msg = t.toast_deleted_group(name);
                    finish_after_mutation(msg, false, from_detail, false, lang)
                }
                other => return Err(Error::InvalidArgument(format!("unknown action: {other}"))),
            };
            res.to_json().map_err(|e| Error::Internal(e.to_string()))
        }

        fn card() -> Result<String, Error> {
            let lang = Lang::from_tag(&sbm::app::host::locale());
            let t = L10n(lang);
            let node = match read_catalog(lang) {
                Ok(CatalogRead::Ok(cat)) => {
                    let regular = cat.users.iter().filter(|u| !u.is_system(cat.uid_min)).count();
                    let admins = cat.users.iter().filter(|u| u.is_admin()).count();
                    UiNode::column(
                        6.0,
                        vec![UiNode::grid(
                            3,
                            8.0,
                            vec![
                                UiNode::stat(t.regular())
                                    .value(regular.to_string())
                                    .tone(UiTone::Primary)
                                    .build(),
                                UiNode::stat(t.admins())
                                    .value(admins.to_string())
                                    .tone(UiTone::Warning)
                                    .build(),
                                UiNode::stat(t.groups())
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
