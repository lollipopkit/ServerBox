//! Standalone `serverbox.storage` plugin for ServerBox App & Monitor.
//!
//! Zero host crate dependencies (`sbm_parser` is NOT imported) and zero `regex`
//! dependency: Linux block device probing (`lsblk`), `/proc/mdstat`, ZFS pools
//! (`zpool`), SMART health (`smartctl`), safety validation, root script
//! generation, and reactive UI live entirely inside this `wasm32-wasip2` plugin.

mod l10n {
    sbm_plugin_sdk::define_l10n!("l10n.toml");
}
pub mod model;

use std::collections::{HashMap, HashSet};

use l10n::L10n;
#[cfg(any(target_arch = "wasm32", test))]
use model::ProbeOutcome;
#[cfg(target_arch = "wasm32")]
use model::{
    ArraysPoolsWatchState, SmartWatchState, WatchLevel, WatchNotice, evaluate_arrays_pools,
    evaluate_disks, merge_pending_notices,
};
use model::{
    BlockDevice, DiskHealth, HealthProbe, HealthVerdict, Maintenance, MdArray, Pool, StorageAction,
    StorageView, busy_reason_label, format_bytes, format_schedule_summary, is_physical_disk,
    suggest_mountpoint,
};
use sbm_plugin_sdk::{
    UiActionResult, UiActionSpec, UiConfirmSpec, UiDataColumn, UiDerived, UiDerivedOp,
    UiHeaderAction, UiItemMenuAction, UiNode, UiOption, UiSheetSpec, UiSpec, UiTone,
    i18n::Lang,
};
use serde_json::{Value, json};

const MAX_ITEMS_IN_UI: usize = 2000;

fn patch_from(obj: Value) -> UiActionResult {
    UiActionResult::from_object(obj)
}

/// Truncates a string to at most `max_bytes` UTF-8 bytes with an ellipsis so
/// host validation caps (Toast <= 1024 B) are never exceeded.
pub use sbm_plugin_sdk::text::truncate_utf8_unicode_ellipsis as truncate_utf8;

pub fn build_spec(lang: Lang) -> UiSpec {
    let t = L10n(lang);
    let c = t.common();

    let disks_tab = UiNode::column(
        10.0,
        vec![
            UiNode::search_bar("storage_search", "query", t.filter_placeholder()),
            UiNode::chip_group(
                "volume_filter",
                vec![
                    UiOption::new("all", c.all()),
                    UiOption::new("mounted", t.mounted()),
                    UiOption::new("free", t.free()),
                    UiOption::new("luks", "LUKS"),
                    UiOption::new("growable", t.growable()),
                ],
            )
            .selected(["all"])
            .bind("volumeFilter")
            .build(),
            UiNode::section_header_bound(t.physical_disks(), "filteredDiskCount"),
            UiNode::item_list("disks_list", "filteredDisks", "path", "title")
                .subtitle_field("subtitle")
                .subtitle_monospace(true)
                .badge_field("healthBadge")
                .tag_field("tag")
                .meta_field("meta")
                .row_action(
                    UiActionSpec::remote("open_disk")
                        .with_from_row("path", "path")
                        .with_send_keys(["viewJson", "healthJson"]),
                )
                .menu_actions(vec![
                    UiItemMenuAction::new(
                        t.inspect_and_smart(),
                        UiActionSpec::remote("open_disk")
                            .with_from_row("path", "path")
                            .with_send_keys(["viewJson", "healthJson"]),
                    )
                    .icon("visibility"),
                    UiItemMenuAction::new(
                        t.short_smart_test(),
                        UiActionSpec::remote("smart_test")
                            .with_arg("long", false)
                            .with_from_row("device", "path"),
                    )
                    .icon("play_arrow"),
                ])
                .empty_text(t.no_physical_disks())
                .empty_icon("storage")
                .build(),
            UiNode::section_header_bound(t.volumes_and_partitions(), "filteredVolumeCount"),
            UiNode::item_list("volumes_list", "filteredVolumes", "path", "title")
                .subtitle_field("subtitle")
                .subtitle_monospace(true)
                .badge_field("badge")
                .tag_field("tag")
                .meta_field("meta")
                .row_action(
                    UiActionSpec::remote("open_volume")
                        .with_from_row("path", "path")
                        .with_send_keys(["viewJson"]),
                )
                .menu_actions(vec![
                    UiItemMenuAction::new(
                        t.manage(),
                        UiActionSpec::remote("open_volume")
                            .with_from_row("path", "path")
                            .with_send_keys(["viewJson"]),
                    )
                    .icon("tune"),
                ])
                .empty_text(t.no_matching_volumes())
                .empty_icon("storage")
                .build(),
        ],
    );

    let raid_tab = UiNode::column(
        10.0,
        vec![
            UiNode::cond("hasMdadm")
                .equals("missing")
                .then(vec![
                    UiNode::empty_builder(t.mdadm_not_installed())
                        .subtitle(t.mdadm_not_installed_sub())
                        .icon("layers")
                        .action(
                            c.install(),
                            UiActionSpec::open_deps(["mdadm"]),
                        )
                        .build(),
                ])
                .otherwise(vec![
                    UiNode::cond("hasMdadm")
                        .equals("ready")
                        .then(vec![UiNode::row(
                            8.0,
                            vec![
                                UiNode::button("create_raid_btn", t.create_raid_array())
                                    .icon("add")
                                    .primary(true)
                                    .disabled_key("cannotCreateRaid")
                                    .action(
                                        UiActionSpec::remote("open_create_raid")
                                            .with_send_keys(["viewJson"]),
                                    )
                                    .build(),
                            ],
                        )])
                        .build(),
                    UiNode::section_header_bound(t.software_raid_arrays(), "raidCount"),
                    UiNode::item_list("raid_list", "raidArrays", "name", "title")
                        .subtitle_field("subtitle")
                        .subtitle_monospace(true)
                        .badge_field("badge")
                        .tag_field("level")
                        .meta_field("meta")
                        .row_action(
                            UiActionSpec::remote("open_raid")
                                .with_from_row("name", "name")
                                .with_send_keys(["viewJson"]),
                        )
                        .menu_actions(vec![
                            UiItemMenuAction::new(
                                t.manage(),
                                UiActionSpec::remote("open_raid")
                                    .with_from_row("name", "name")
                                    .with_send_keys(["viewJson"]),
                            )
                            .icon("tune"),
                        ])
                        .empty_text(t.no_software_raid_arrays())
                        .empty_icon("layers")
                        .build(),
                ])
                .build(),
        ],
    );

    let zfs_tab = UiNode::column(
        10.0,
        vec![
            UiNode::cond("hasZpool")
                .equals("missing")
                .then(vec![
                    UiNode::empty_builder(t.zpool_not_installed())
                        .subtitle(t.zpool_not_installed_sub())
                        .icon("layers")
                        .action(
                            t.install_guide(),
                            UiActionSpec::open_deps(["zpool"]),
                        )
                        .build(),
                ])
                .otherwise(vec![
                    UiNode::cond("hasZpool")
                        .equals("ready")
                        .then(vec![UiNode::row(
                            8.0,
                            vec![
                                UiNode::button("create_pool_btn", t.create_zfs_pool())
                                    .icon("add")
                                    .primary(true)
                                    .disabled_key("noFreeDevices")
                                    .action(
                                        UiActionSpec::remote("open_pool_form")
                                            .with_arg("mode", "create")
                                            .with_send_keys(["viewJson"]),
                                    )
                                    .build(),
                            ],
                        )])
                        .build(),
                    UiNode::section_header_bound(t.zfs_pools(), "poolCount"),
                    UiNode::item_list("pool_list", "zfsPools", "name", "title")
                        .subtitle_field("subtitle")
                        .subtitle_monospace(true)
                        .badge_field("badge")
                        .tag_field("tag")
                        .meta_field("meta")
                        .row_action(
                            UiActionSpec::remote("open_pool")
                                .with_from_row("name", "name")
                                .with_send_keys(["viewJson"]),
                        )
                        .menu_actions(vec![
                            UiItemMenuAction::new(
                                t.manage(),
                                UiActionSpec::remote("open_pool")
                                    .with_from_row("name", "name")
                                    .with_send_keys(["viewJson"]),
                            )
                            .icon("tune"),
                            UiItemMenuAction::new(
                                t.scrub_menu(),
                                UiActionSpec::remote("scrub_pool").with_from_row("name", "name"),
                            )
                            .icon("play_arrow"),
                        ])
                        .empty_text(t.no_zfs_pools())
                        .empty_icon("layers")
                        .build(),
                ])
                .build(),
        ],
    );

    let maintenance_tab = UiNode::column(
        10.0,
        vec![
            UiNode::item_list("maintenance_list", "maintenanceTasks", "id", "title")
                .subtitle_field("subtitle")
                .badge_field("badge")
                .meta_field("meta")
                .row_action(
                    UiActionSpec::remote("open_schedule")
                        .with_from_row("taskId", "id")
                        .with_from_row("title", "title")
                        .with_from_row("every", "every")
                        .with_from_row("atTime", "atTime")
                        .with_from_row("day", "day"),
                )
                .menu_actions(vec![
                    UiItemMenuAction::new(
                        t.edit_schedule(),
                        UiActionSpec::remote("open_schedule")
                            .with_from_row("taskId", "id")
                            .with_from_row("title", "title")
                            .with_from_row("every", "every")
                            .with_from_row("atTime", "atTime")
                            .with_from_row("day", "day"),
                    )
                    .icon("schedule"),
                    UiItemMenuAction::new(
                        c.run_now(),
                        UiActionSpec::remote("run_maintenance")
                            .with_from_row("taskId", "id"),
                    )
                    .icon("play_arrow"),
                ])
                .empty_text(t.scheduled_maintenance_requires_monitor())
                .empty_icon("schedule")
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
                    UiNode::stat(t.disks())
                        .value_key("diskCountText")
                        .delta_key("totalCapacityText")
                        .build(),
                    UiNode::stat(t.mounted())
                        .value_key("mountedCountText")
                        .delta_key("freeCountText")
                        .build(),
                    UiNode::stat("RAID / ZFS")
                        .value_key("arraysPoolsText")
                        .delta_key("healthDeltaText")
                        .build(),
                ],
            ),
            UiNode::cond("smartLocked")
                .truthy(true)
                .then(vec![
                    UiNode::banner("SMART")
                        .icon("lock")
                        .title(t.smart_root_required_title())
                        .trailing(t.read_smart())
                        .tone(UiTone::Warning)
                        .action(
                            UiActionSpec::remote("load_health").with_send_keys(["viewJson"]),
                        )
                        .build(),
                ])
                .build(),
            UiNode::cond("activityNotice")
                .truthy(true)
                .then(vec![
                    UiNode::banner(t.banner_active())
                        .icon("info")
                        .title_key("activityNotice")
                        .trailing(c.refresh())
                        .tone(UiTone::Info)
                        .action(UiActionSpec::remote("load"))
                        .build(),
                ])
                .build(),
            UiNode::cond("unsupportedText")
                .truthy(true)
                .then(vec![
                    UiNode::empty_builder(c.unavailable())
                        .subtitle_key("unsupportedText")
                        .icon("storage")
                        .build(),
                ])
                .otherwise(vec![
                    UiNode::tabs(
                        "storage_tabs",
                        vec![
                            UiOption::new("disks", t.disks()),
                            UiOption::new("raid", "RAID"),
                            UiOption::new("zfs", "ZFS"),
                            UiOption::new("maintenance", t.maintenance()),
                        ],
                    )
                    .selected("disks")
                    .bind("tab")
                    .build(),
                    UiNode::cond("tab")
                        .equals("disks")
                        .then(vec![disks_tab])
                        .build(),
                    UiNode::cond("tab")
                        .equals("raid")
                        .then(vec![raid_tab])
                        .build(),
                    UiNode::cond("tab")
                        .equals("zfs")
                        .then(vec![zfs_tab])
                        .build(),
                    UiNode::cond("tab")
                        .equals("maintenance")
                        .then(vec![maintenance_tab])
                        .build(),
                ])
                .build(),
        ],
    );

    // -------------------------------------------------------------------------
    // Sheets
    // -------------------------------------------------------------------------

    let disk_detail_sheet = UiSheetSpec::new(
        t.sheet_disk_detail("{{detailTitle}}"),
        UiNode::column(
            10.0,
            vec![
                UiNode::text_bound("detailSummary")
                    .style("body")
                    .monospace(true)
                    .build(),
                UiNode::row(
                    8.0,
                    vec![
                        UiNode::cond("detailCanSmart")
                            .truthy(true)
                            .then(vec![
                                UiNode::button("disk_smart_short", t.short_smart_btn())
                                    .icon("play_arrow")
                                    .action(
                                        UiActionSpec::remote("smart_test")
                                            .with_arg("long", false)
                                            .with_arg("fromSheet", true)
                                            .with_send_keys(["activeDevice"]),
                                    )
                                    .build(),
                                UiNode::button("disk_smart_long", t.long_smart_btn())
                                    .icon("schedule")
                                    .action(
                                        UiActionSpec::remote("smart_test")
                                            .with_arg("long", true)
                                            .with_arg("fromSheet", true)
                                            .with_send_keys(["activeDevice"]),
                                    )
                                    .build(),
                            ])
                            .build(),
                        UiNode::cond("detailCanPartition")
                            .truthy(true)
                            .then(vec![
                                UiNode::button("disk_init_gpt", t.initialize_gpt())
                                    .icon("storage")
                                    .destructive(true)
                                    .action(
                                        UiActionSpec::remote("prepare_confirm")
                                            .with_arg("op", "partition")
                                            .with_send_keys(["activeDevice"]),
                                    )
                                    .build(),
                            ])
                            .build(),
                        UiNode::cond("detailCanFormat")
                            .truthy(true)
                            .then(vec![
                                UiNode::button("disk_format_btn", t.format_btn())
                                    .icon("delete")
                                    .destructive(true)
                                    .action(
                                        UiActionSpec::remote("open_format")
                                            .with_send_keys(["activeDevice", "viewJson"]),
                                    )
                                    .build(),
                            ])
                            .build(),
                    ],
                ),
                UiNode::cond("hasSmartAttrs")
                    .truthy(true)
                    .then(vec![
                        UiNode::section_header(t.smart_attributes()),
                        UiNode::data_table(
                            "smart_attrs_table",
                            "smartAttrs",
                            "key",
                            vec![
                                UiDataColumn::new("name", t.col_attribute()).flex(3),
                                UiDataColumn::new("value", t.col_val()).numeric().hide_on_narrow(),
                                UiDataColumn::new("thresh", t.col_thr()).numeric().hide_on_narrow(),
                                UiDataColumn::new("raw", t.col_raw()).flex(2).monospace(),
                                UiDataColumn::new("status", c.status()).badge(),
                            ],
                        )
                        .empty_text(t.no_smart_attributes())
                        .dense(true)
                        .build(),
                    ])
                    .build(),
                UiNode::cond("hasSmartTests")
                    .truthy(true)
                    .then(vec![
                        UiNode::section_header(t.self_test_history()),
                        UiNode::log_view_bound("smartTests"),
                    ])
                    .build(),
            ],
        ),
    );

    let volume_detail_sheet = UiSheetSpec::new(
        t.sheet_volume_detail("{{detailTitle}}"),
        UiNode::column(
            10.0,
            vec![
                UiNode::text_bound("detailSummary")
                    .style("body")
                    .monospace(true)
                    .build(),
                UiNode::cond("volCanMount")
                    .truthy(true)
                    .then(vec![
                        UiNode::button("vol_mount_btn", t.mount_filesystem())
                            .icon("folder")
                            .primary(true)
                            .action(
                                UiActionSpec::remote("open_mount")
                                    .with_send_keys(["activeDevice", "viewJson"]),
                            )
                            .build(),
                    ])
                    .build(),
                UiNode::cond("volCanUnmount")
                    .truthy(true)
                    .then(vec![
                        UiNode::button("vol_unmount_btn", t.unmount())
                            .icon("stop")
                            .destructive(true)
                            .action(
                                UiActionSpec::remote("exec_direct")
                                    .with_arg("op", "unmount")
                                    .with_send_keys(["activeDevice", "mountPoint"])
                                    .with_confirm(
                                        UiConfirmSpec::new(
                                            t.confirm_unmount_title(),
                                            t.confirm_unmount_body(),
                                        )
                                        .confirm_label(t.unmount())
                                        .destructive(true),
                                    ),
                            )
                            .build(),
                    ])
                    .build(),
                UiNode::cond("volCanUnlock")
                    .truthy(true)
                    .then(vec![
                        UiNode::button("vol_unlock_btn", t.unlock_luks())
                            .icon("key")
                            .primary(true)
                            .action(
                                UiActionSpec::remote("open_unlock")
                                    .with_send_keys(["activeDevice"]),
                            )
                            .build(),
                    ])
                    .build(),
                UiNode::cond("volCanLock")
                    .truthy(true)
                    .then(vec![
                        UiNode::button("vol_lock_btn", t.lock_luks())
                            .icon("lock")
                            .action(
                                UiActionSpec::remote("exec_direct")
                                    .with_arg("op", "lock")
                                    .with_send_keys(["activeDevice"])
                                    .with_confirm(
                                        UiConfirmSpec::new(
                                            t.confirm_lock_luks_title(),
                                            t.confirm_lock_luks_body(),
                                        )
                                        .confirm_label(t.lock_btn())
                                        .destructive(true),
                                    ),
                            )
                            .build(),
                    ])
                    .build(),
                UiNode::cond("volCanGrowPart")
                    .truthy(true)
                    .then(vec![
                        UiNode::button("vol_grow_part_btn", t.grow_partition_to_fill())
                            .icon("add")
                            .action(
                                UiActionSpec::remote("exec_direct")
                                    .with_arg("op", "grow_partition")
                                    .with_send_keys(["activeDevice"])
                                    .with_confirm(
                                        UiConfirmSpec::new(
                                            t.confirm_grow_partition_title(),
                                            t.confirm_grow_partition_body(),
                                        )
                                        .confirm_label(t.grow_btn())
                                        .destructive(true),
                                    ),
                            )
                            .build(),
                    ])
                    .build(),
                UiNode::cond("volCanExpandFs")
                    .truthy(true)
                    .then(vec![
                        UiNode::button("vol_expand_fs_btn", t.expand_filesystem_online())
                            .icon("add")
                            .action(
                                UiActionSpec::remote("exec_direct")
                                    .with_arg("op", "expand_fs")
                                    .with_send_keys(["activeDevice"]),
                            )
                            .build(),
                    ])
                    .build(),
                UiNode::cond("detailCanFormat")
                    .truthy(true)
                    .then(vec![
                        UiNode::button("vol_format_btn", t.format_volume())
                            .icon("delete")
                            .destructive(true)
                            .action(
                                UiActionSpec::remote("open_format")
                                    .with_send_keys(["activeDevice", "viewJson"]),
                            )
                            .build(),
                    ])
                    .build(),
            ],
        ),
    );

    let mount_sheet = UiSheetSpec::new(
        t.sheet_mount_device("{{activeDevice}}"),
        UiNode::column(
            10.0,
            vec![
                UiNode::kv_bound(t.field_device(), "activeDevice", true),
                UiNode::input("mount_path_input")
                    .label(t.mountpoint())
                    .placeholder("/mnt/data")
                    .bind("mountPoint")
                    .build(),
                UiNode::switch("mount_persist_switch", t.mount_on_boot())
                    .subtitle(t.mount_on_boot_sub())
                    .value(true)
                    .bind("mountPersist")
                    .build(),
                UiNode::switch("mount_own_switch", t.assign_ownership())
                    .subtitle(t.assign_ownership_sub())
                    .bind("mountOwn")
                    .build(),
            ],
        ),
    )
    .submit(
        t.mount_btn(),
        UiActionSpec::remote("exec_direct")
            .with_arg("op", "mount")
            .with_send_keys(["activeDevice", "mountPoint", "mountPersist", "mountOwn"]),
    );

    let format_sheet = UiSheetSpec::new(
        t.sheet_format_device("{{activeDevice}}"),
        UiNode::column(
            10.0,
            vec![
                UiNode::banner(t.banner_destructive())
                    .icon("warning")
                    .title(t.format_erases_all_data())
                    .tone(UiTone::Danger)
                    .build(),
                UiNode::select(
                    "format_fs_select",
                    vec![
                        UiOption::new("ext4", "ext4"),
                        UiOption::new("xfs", "xfs"),
                        UiOption::new("btrfs", "btrfs"),
                    ],
                )
                .label(t.field_filesystem())
                .value("ext4")
                .bind("formatFs")
                .build(),
                UiNode::input("format_label_input")
                    .label(t.label_optional())
                    .placeholder(t.label_hint())
                    .bind("formatLabel")
                    .build(),
                UiNode::cond("hasCryptsetup")
                    .truthy(true)
                    .then(vec![
                        UiNode::switch("format_encrypt_switch", t.encrypt_luks2())
                            .subtitle(t.encrypt_luks2_sub())
                            .bind("formatEncrypt")
                            .build(),
                    ])
                    .build(),
                UiNode::cond("formatEncrypt")
                    .truthy(true)
                    .then(vec![
                        UiNode::input("format_pass_input")
                            .label(t.luks_passphrase_label())
                            .placeholder(t.enter_passphrase())
                            .bind("secretPass")
                            .obscure(true)
                            .build(),
                        UiNode::input("format_pass_confirm_input")
                            .label(t.confirm_passphrase())
                            .placeholder(t.reenter_passphrase())
                            .bind("secretPassConfirm")
                            .obscure(true)
                            .build(),
                    ])
                    .build(),
            ],
        ),
    )
    .submit(
        t.continue_btn(),
        UiActionSpec::remote("prepare_confirm")
            .with_arg("op", "format")
            .with_send_keys([
                "activeDevice",
                "formatFs",
                "formatLabel",
                "formatEncrypt",
                "secretPass",
                "secretPassConfirm",
            ]),
    )
    .destructive(true);

    let unlock_sheet = UiSheetSpec::new(
        t.sheet_unlock_device("{{activeDevice}}"),
        UiNode::column(
            10.0,
            vec![
                UiNode::kv_bound(t.luks_container(), "activeDevice", true),
                UiNode::input("unlock_pass_input")
                    .label(t.passphrase())
                    .placeholder(t.enter_luks_passphrase())
                    .bind("secretPass")
                    .obscure(true)
                    .build(),
            ],
        ),
    )
    .submit(
        c.unlock(),
        UiActionSpec::remote("exec_direct")
            .with_arg("op", "unlock")
            .with_send_keys(["activeDevice", "secretPass"]),
    );

    let raid_detail_sheet = UiSheetSpec::new(
        "RAID · /dev/{{activeArray}}",
        UiNode::column(
            10.0,
            vec![
                UiNode::text_bound("detailSummary")
                    .style("body")
                    .monospace(true)
                    .build(),
                UiNode::row(
                    8.0,
                    vec![
                        UiNode::button("raid_add_btn", t.add_device())
                            .icon("add")
                            .disabled_key("noFreeDevices")
                            .action(
                                UiActionSpec::remote("open_pick_device")
                                    .with_arg("mode", "add_to_raid")
                                    .with_send_keys(["activeArray", "viewJson"]),
                            )
                            .build(),
                        UiNode::cond("detailCanSmart")
                            .truthy(true)
                            .then(vec![
                                UiNode::button("raid_grow_btn", t.grow_raid())
                                    .icon("add")
                                    .disabled_key("noFreeDevices")
                                    .action(
                                        UiActionSpec::remote("open_pick_device")
                                            .with_arg("mode", "grow_raid")
                                            .with_send_keys(["activeArray", "viewJson"]),
                                    )
                                    .build(),
                            ])
                            .build(),
                        UiNode::button("raid_delete_btn", t.delete_raid())
                            .icon("delete")
                            .destructive(true)
                            .action(
                                UiActionSpec::remote("prepare_confirm")
                                    .with_arg("op", "delete_raid")
                                    .with_send_keys(["activeArray"]),
                            )
                            .build(),
                    ],
                ),
                UiNode::section_header(t.members_tap_to_remove()),
                UiNode::item_list("raid_members_list", "detailRows", "name", "title")
                    .subtitle_field("subtitle")
                    .subtitle_monospace(true)
                    .badge_field("badge")
                    .row_action(
                        UiActionSpec::remote("prepare_confirm")
                            .with_arg("op", "remove_from_raid")
                            .with_from_row("device", "path")
                            .with_send_keys(["activeArray"]),
                    )
                    .empty_text(t.no_members())
                    .empty_icon("storage")
                    .build(),
            ],
        ),
    );

    let create_raid_sheet = UiSheetSpec::new(
        t.create_software_raid(),
        UiNode::column(
            10.0,
            vec![
                UiNode::input("raid_name_input")
                    .label(t.array_name_label())
                    .placeholder("md0")
                    .bind("formName")
                    .build(),
                UiNode::select(
                    "raid_level_select",
                    vec![
                        UiOption::new("0", t.raid_level_0()),
                        UiOption::new("1", t.raid_level_1()),
                        UiOption::new("5", t.raid_level_5()),
                        UiOption::new("6", t.raid_level_6()),
                        UiOption::new("10", t.raid_level_10()),
                    ],
                )
                .label(t.raid_level_label())
                .value("1")
                .bind("formLayout")
                .build(),
                UiNode::kv_bound(t.selected_devices(), "selectedSummary", true),
                UiNode::item_list("raid_free_devices", "pickerRows", "path", "title")
                    .subtitle_field("subtitle")
                    .subtitle_monospace(true)
                    .badge_field("badge")
                    .meta_field("meta")
                    .enabled_field("selected")
                    .toggle_action(
                        UiActionSpec::remote("toggle_device")
                            .with_from_row("path", "path")
                            .with_send_keys(["selectedDevices", "viewJson"]),
                    )
                    .empty_text(t.no_free_devices())
                    .empty_icon("storage")
                    .build(),
            ],
        ),
    )
    .submit(
        t.continue_btn(),
        UiActionSpec::remote("prepare_confirm")
            .with_arg("op", "create_raid")
            .with_send_keys(["formName", "formLayout", "selectedDevices"]),
    )
    .destructive(true);

    let pool_detail_sheet = UiSheetSpec::new(
        t.sheet_pool_detail("{{activePool}}"),
        UiNode::column(
            10.0,
            vec![
                UiNode::text_bound("detailSummary")
                    .style("body")
                    .monospace(true)
                    .build(),
                UiNode::row(
                    8.0,
                    vec![
                        UiNode::button("pool_scrub_btn", t.scrub_btn())
                            .icon("play_arrow")
                            .action(
                                UiActionSpec::remote("scrub_pool")
                                    .with_arg("fromSheet", true)
                                    .with_send_keys(["activePool"]),
                            )
                            .build(),
                        UiNode::button("pool_add_vdev_btn", t.add_vdev())
                            .icon("add")
                            .disabled_key("noFreeDevices")
                            .action(
                                UiActionSpec::remote("open_pool_form")
                                    .with_arg("mode", "add_vdev")
                                    .with_arg("fromSheet", true)
                                    .with_send_keys(["activePool", "viewJson"]),
                            )
                            .build(),
                        UiNode::button("pool_add_spare_btn", t.add_spare())
                            .icon("add")
                            .disabled_key("noFreeDevices")
                            .action(
                                UiActionSpec::remote("open_pick_device")
                                    .with_arg("mode", "add_spare")
                                    .with_send_keys(["activePool", "viewJson"]),
                            )
                            .build(),
                        UiNode::button("pool_destroy_btn", t.destroy_btn())
                            .icon("delete")
                            .destructive(true)
                            .action(
                                UiActionSpec::remote("prepare_confirm")
                                    .with_arg("op", "destroy_pool")
                                    .with_send_keys(["activePool"]),
                            )
                            .build(),
                    ],
                ),
                UiNode::section_header(t.vdevs_and_devices_header()),
                UiNode::item_list("pool_vdevs_list", "detailRows", "key", "title")
                    .subtitle_field("subtitle")
                    .subtitle_monospace(true)
                    .badge_field("badge")
                    .tag_field("tag")
                    .meta_field("meta")
                    .row_action(
                        UiActionSpec::remote("open_vdev")
                            .with_from_row("vdev", "name")
                            .with_from_row("canReplace", "canReplace")
                            .with_from_row("canAttach", "canAttach")
                            .with_from_row("canRemove", "canRemove")
                            .with_from_row("canOnline", "canOnline")
                            .with_from_row("summary", "summary")
                            .with_send_keys(["activePool"]),
                    )
                    .empty_text(t.no_vdevs_reported())
                    .empty_icon("layers")
                    .build(),
            ],
        ),
    );

    let vdev_detail_sheet = UiSheetSpec::new(
        t.sheet_device_detail("{{activeVdev}}"),
        UiNode::column(
            10.0,
            vec![
                UiNode::text_bound("detailSummary")
                    .style("body")
                    .monospace(true)
                    .build(),
                UiNode::cond("volCanMount")
                    .truthy(true)
                    .then(vec![
                        UiNode::button("vdev_replace_btn", t.replace_with_free_device())
                            .icon("refresh")
                            .destructive(true)
                            .disabled_key("noFreeDevices")
                            .action(
                                UiActionSpec::remote("open_pick_device")
                                    .with_arg("mode", "replace_in_pool")
                                    .with_send_keys(["activePool", "activeVdev", "viewJson"]),
                            )
                            .build(),
                    ])
                    .build(),
                UiNode::cond("volCanUnmount")
                    .truthy(true)
                    .then(vec![
                        UiNode::button("vdev_attach_btn", t.attach_mirror_device())
                            .icon("add")
                            .destructive(true)
                            .disabled_key("noFreeDevices")
                            .action(
                                UiActionSpec::remote("open_pick_device")
                                    .with_arg("mode", "attach_to_pool")
                                    .with_send_keys(["activePool", "activeVdev", "viewJson"]),
                            )
                            .build(),
                    ])
                    .build(),
                UiNode::cond("volCanUnlock")
                    .truthy(true)
                    .then(vec![
                        UiNode::button("vdev_online_btn", t.bring_online())
                            .icon("play_arrow")
                            .primary(true)
                            .action(
                                UiActionSpec::remote("exec_direct")
                                    .with_arg("op", "online_in_pool")
                                    .with_send_keys(["activePool", "activeVdev"]),
                            )
                            .build(),
                    ])
                    .build(),
                UiNode::cond("volCanLock")
                    .truthy(true)
                    .then(vec![
                        UiNode::button("vdev_remove_btn", t.remove_from_pool())
                            .icon("delete")
                            .destructive(true)
                            .action(
                                UiActionSpec::remote("exec_direct")
                                    .with_arg("op", "remove_from_pool")
                                    .with_send_keys(["activePool", "activeVdev"])
                                    .with_confirm(
                                        UiConfirmSpec::new(
                                            t.confirm_remove_vdev_title(),
                                            t.confirm_remove_vdev_body(),
                                        )
                                        .confirm_label(c.remove())
                                        .destructive(true),
                                    ),
                            )
                            .build(),
                    ])
                    .build(),
            ],
        ),
    );

    let pool_vdev_sheet = UiSheetSpec::new(
        "{{pickTitle}}",
        UiNode::column(
            10.0,
            vec![
                UiNode::cond("pickMode")
                    .equals("create")
                    .then(vec![
                        UiNode::input("pool_name_input")
                            .label(t.pool_name_label())
                            .placeholder("tank")
                            .bind("formName")
                            .build(),
                    ])
                    .otherwise(vec![UiNode::kv_bound(t.field_pool(), "activePool", true)])
                    .build(),
                UiNode::select(
                    "pool_layout_select",
                    vec![
                        UiOption::new("stripe", t.pool_layout_stripe()),
                        UiOption::new("mirror", t.pool_layout_mirror()),
                        UiOption::new("raidz1", t.pool_layout_raidz1()),
                        UiOption::new("raidz2", t.pool_layout_raidz2()),
                        UiOption::new("raidz3", t.pool_layout_raidz3()),
                    ],
                )
                .label(t.vdev_layout_label())
                .value("mirror")
                .bind("formLayout")
                .build(),
                UiNode::kv_bound(t.selected_devices(), "selectedSummary", true),
                UiNode::item_list("pool_free_devices", "pickerRows", "path", "title")
                    .subtitle_field("subtitle")
                    .subtitle_monospace(true)
                    .badge_field("badge")
                    .meta_field("meta")
                    .enabled_field("selected")
                    .toggle_action(
                        UiActionSpec::remote("toggle_device")
                            .with_from_row("path", "path")
                            .with_send_keys(["selectedDevices", "viewJson"]),
                    )
                    .empty_text(t.no_free_devices())
                    .empty_icon("storage")
                    .build(),
            ],
        ),
    )
    .submit(
        t.continue_btn(),
        UiActionSpec::remote("prepare_confirm")
            .with_arg("op", "pool_vdev")
            .with_send_keys([
                "pickMode",
                "activePool",
                "formName",
                "formLayout",
                "selectedDevices",
            ]),
    )
    .destructive(true);

    let pick_device_sheet = UiSheetSpec::new(
        "{{pickTitle}}",
        UiNode::column(
            10.0,
            vec![
                UiNode::item_list("pick_single_device", "pickerRows", "path", "title")
                    .subtitle_field("subtitle")
                    .subtitle_monospace(true)
                    .badge_field("badge")
                    .meta_field("meta")
                    .row_action(
                        UiActionSpec::remote("prepare_confirm")
                            .with_arg("op", "picked_device")
                            .with_from_row("device", "path")
                            .with_send_keys(["pickMode", "activeArray", "activePool", "activeVdev"]),
                    )
                    .empty_text(t.no_free_devices())
                    .empty_icon("storage")
                    .build(),
            ],
        ),
    );

    let confirm_action_sheet = UiSheetSpec::new(
        t.confirm_storage_change(),
        UiNode::column(
            10.0,
            vec![
                UiNode::banner(t.banner_destructive())
                    .icon("warning")
                    .title_key("confirmTitle")
                    .tone(UiTone::Danger)
                    .build(),
                UiNode::text_bound("confirmDetail")
                    .style("body")
                    .monospace(true)
                    .build(),
                UiNode::kv_bound(t.type_to_confirm(), "confirmExpected", true),
                UiNode::input("confirm_word_input")
                    .label(t.confirmation_label())
                    .placeholder(t.type_exact_target_placeholder())
                    .bind("confirmInput")
                    .build(),
            ],
        ),
    )
    .submit(
        t.execute_btn(),
        UiActionSpec::remote("execute_confirmed").with_send_keys([
            "confirmActionJson",
            "confirmExpected",
            "confirmInput",
            "secretPass",
        ]),
    )
    .destructive(true);

    let schedule_sheet = UiSheetSpec::new(
        "{{detailTitle}}",
        UiNode::column(
            10.0,
            vec![
                UiNode::select(
                    "schedule_every",
                    vec![
                        UiOption::new("off", t.off()),
                        UiOption::new("weekly", t.weekly()),
                        UiOption::new("monthly", t.monthly()),
                    ],
                )
                .label(t.cadence())
                .value("off")
                .bind("formLayout")
                .build(),
                UiNode::cond("formLayout")
                    .equals("weekly")
                    .then(vec![
                        UiNode::select(
                            "schedule_weekday",
                            vec![
                                UiOption::new("0", t.weekday_mon()),
                                UiOption::new("1", t.weekday_tue()),
                                UiOption::new("2", t.weekday_wed()),
                                UiOption::new("3", t.weekday_thu()),
                                UiOption::new("4", t.weekday_fri()),
                                UiOption::new("5", t.weekday_sat()),
                                UiOption::new("6", t.weekday_sun()),
                            ],
                        )
                        .label(t.day_of_week())
                        .value("6")
                        .bind("formatLabel")
                        .build(),
                    ])
                    .build(),
                UiNode::cond("formLayout")
                    .equals("monthly")
                    .then(vec![
                        UiNode::input("schedule_monthday")
                            .label(t.day_of_month())
                            .placeholder("1")
                            .value("1")
                            .bind("mountPoint")
                            .build(),
                    ])
                    .build(),
                UiNode::cond("formLayout")
                    .equals("off")
                    .otherwise(vec![
                        UiNode::input("schedule_at")
                            .label(t.time_hhmm())
                            .placeholder("03:00")
                            .value("03:00")
                            .bind("formName")
                            .build(),
                    ])
                    .build(),
            ],
        ),
    )
    .submit(
        c.save(),
        UiActionSpec::remote("save_schedule").with_send_keys([
            "activeDevice",
            "formLayout",
            "formName",
            "formatLabel",
            "mountPoint",
        ]),
    );

    UiSpec::new(root)
        .state("tab", json!("disks"))
        .state("query", json!(""))
        .state("volumeFilter", json!("all"))
        .state("unsupportedText", json!(""))
        .state("smartLocked", json!(false))
        .state("activityNotice", json!(""))
        .state("diskCountText", json!("0"))
        .state("totalCapacityText", json!(""))
        .state("mountedCountText", json!("0"))
        .state("freeCountText", json!(""))
        .state("arraysPoolsText", json!("0"))
        .state("healthDeltaText", json!(""))
        .state("hasMdadm", json!("loading"))
        .state("hasZpool", json!("loading"))
        .state("hasCryptsetup", json!(false))
        .state("noFreeDevices", json!(true))
        .state("cannotCreateRaid", json!(true))
        .state("viewJson", json!(""))
        .state("healthJson", json!(""))
        .state("disks", json!([]))
        .state("volumes", json!([]))
        .state("raidArrays", json!([]))
        .state("zfsPools", json!([]))
        .state("maintenanceTasks", json!([]))
        // Sheet context (shared across mutually exclusive sheets, keeping total keys <= 64)
        .state("activeDevice", json!(""))
        .state("activeArray", json!(""))
        .state("activePool", json!(""))
        .state("activeVdev", json!(""))
        .state("detailTitle", json!(""))
        .state("detailSummary", json!(""))
        .state("detailRows", json!([]))
        .state("detailCanSmart", json!(false))
        .state("detailCanPartition", json!(false))
        .state("detailCanFormat", json!(false))
        .state("hasSmartAttrs", json!(false))
        .state("smartAttrs", json!([]))
        .state("hasSmartTests", json!(false))
        .state("smartTests", json!([]))
        .state("volCanMount", json!(false))
        .state("volCanUnmount", json!(false))
        .state("volCanUnlock", json!(false))
        .state("volCanLock", json!(false))
        .state("volCanGrowPart", json!(false))
        .state("volCanExpandFs", json!(false))
        .state("mountPoint", json!(""))
        .state("mountPersist", json!(true))
        .state("mountOwn", json!(false))
        .state("formatFs", json!("ext4"))
        .state("formatLabel", json!(""))
        .state("formatEncrypt", json!(false))
        .state("secretPass", json!(""))
        .state("secretPassConfirm", json!(""))
        .state("pickMode", json!(""))
        .state("pickTitle", json!(""))
        .state("formName", json!(""))
        .state("formLayout", json!("1"))
        .state("selectedDevices", json!([]))
        .state("selectedSummary", json!(t.zero_selected()))
        .state("pickerRows", json!([]))
        .state("confirmTitle", json!(""))
        .state("confirmDetail", json!(""))
        .state("confirmExpected", json!(""))
        .state("confirmInput", json!(""))
        .state("confirmActionJson", json!(""))
        .derived(
            UiDerived::new("filteredDisks", "disks").op(UiDerivedOp::search(
                "query",
                ["title", "subtitle", "path", "healthBadge"],
            )),
        )
        .derived(UiDerived::new("filteredDiskCount", "filteredDisks").op(UiDerivedOp::count()))
        .derived(
            UiDerived::new("filteredVolumes", "volumes")
                .op(UiDerivedOp::filter_eq("filterGroup")
                    .with_value_key("volumeFilter")
                    .with_ignore_values(["all"]))
                .op(UiDerivedOp::search(
                    "query",
                    ["title", "subtitle", "path", "badge"],
                )),
        )
        .derived(
            UiDerived::new("filteredVolumeCount", "filteredVolumes").op(UiDerivedOp::count()),
        )
        .derived(UiDerived::new("raidCount", "raidArrays").op(UiDerivedOp::count()))
        .derived(UiDerived::new("poolCount", "zfsPools").op(UiDerivedOp::count()))
        .sheet("disk_detail", disk_detail_sheet)
        .sheet("volume_detail", volume_detail_sheet)
        .sheet("mount_sheet", mount_sheet)
        .sheet("format_sheet", format_sheet)
        .sheet("unlock_sheet", unlock_sheet)
        .sheet("raid_detail", raid_detail_sheet)
        .sheet("create_raid_sheet", create_raid_sheet)
        .sheet("pool_detail", pool_detail_sheet)
        .sheet("vdev_detail", vdev_detail_sheet)
        .sheet("pool_vdev_sheet", pool_vdev_sheet)
        .sheet("pick_device_sheet", pick_device_sheet)
        .sheet("confirm_action", confirm_action_sheet)
        .sheet("schedule_sheet", schedule_sheet)
        .header_action(UiHeaderAction::new(
            "refresh",
            c.refresh(),
            "refresh",
            UiActionSpec::remote("load"),
        ))
        .init_action("load")
        .refresh_action("load")
}

// -----------------------------------------------------------------------------
// Pure state-building & row projection helpers (fully unit-tested)
// -----------------------------------------------------------------------------

fn smart_badge(h: Option<&DiskHealth>, lang: Lang) -> String {
    let t = L10n(lang);
    match h {
        None => String::new(),
        Some(h) => match h.verdict {
            HealthVerdict::Healthy => match h.temperature {
                Some(temp) => t.healthy_temp(format!("{temp:.0}")),
                None => t.healthy().into(),
            },
            HealthVerdict::Wearing => t.wearing_bad_sectors(h.bad_sectors.unwrap_or(0)),
            HealthVerdict::Failing => t.failing().into(),
            HealthVerdict::Asleep => t.standby().into(),
            HealthVerdict::Unsupported => t.no_smart().into(),
        },
    }
}

fn disk_rows(view: &StorageView, health_map: &HashMap<&str, &DiskHealth>, lang: Lang) -> Vec<Value> {
    let t = L10n(lang);
    let mut rows = Vec::new();
    for disk in view.disks.iter().filter(|d| is_physical_disk(d)) {
        if rows.len() >= MAX_ITEMS_IN_UI {
            break;
        }
        let h = health_map.get(disk.path.as_str()).copied();
        let title = match &disk.model {
            Some(m) => format!("{} · {}", disk.name, m),
            None => disk.name.clone(),
        };
        let mut sub_parts = vec![disk.path.clone(), format_bytes(disk.size)];
        if let Some(tran) = &disk.transport {
            sub_parts.push(tran.to_ascii_uppercase());
        }
        sub_parts.push(if disk.rotational { "HDD" } else { "SSD" }.into());
        if disk.removable {
            sub_parts.push(t.removable().into());
        }
        let tag = if let Some(why) = view.busy.get(&disk.path) {
            busy_reason_label(why, lang).to_string()
        } else {
            t.free().into()
        };
        let meta = match h {
            Some(h) if h.testing.is_some() => t.smart_test_remaining(h.testing.unwrap_or(0)),
            Some(h) if h.power_on_hours.is_some() => {
                format!("{}h", h.power_on_hours.unwrap_or(0))
            }
            _ => t.parts_count(disk.children.len()),
        };
        rows.push(json!({
            "path": disk.path,
            "title": title,
            "subtitle": sub_parts.join(" · "),
            "healthBadge": smart_badge(h, lang),
            "tag": tag,
            "meta": meta,
        }));
    }
    rows
}

fn volume_rows(view: &StorageView, lang: Lang) -> Vec<Value> {
    let t = L10n(lang);
    let c = t.common();
    let mut rows = Vec::new();
    let mut seen = HashSet::new();
    let growable_parts: HashSet<&str> = view
        .growable_partitions
        .iter()
        .map(String::as_str)
        .collect();
    let system_set: HashSet<&str> = view.system.iter().map(String::as_str).collect();
    let free_set: HashSet<&str> = view.free.iter().map(String::as_str).collect();

    for disk in view.disks.iter().filter(|d| is_physical_disk(d)) {
        for dev in disk.walk() {
            if rows.len() >= MAX_ITEMS_IN_UI {
                break;
            }
            // Show all non-disk volumes plus standalone formatted/mounted/LUKS disks.
            let is_top_disk = dev.kind == "disk";
            if is_top_disk && !dev.children.is_empty() && dev.fstype.is_none() && !dev.mounted {
                continue;
            }
            if !seen.insert(dev.path.clone()) {
                continue;
            }
            let title = match &dev.label {
                Some(label) => format!("{} ({})", dev.name, label),
                None => dev.name.clone(),
            };
            let mut sub = vec![dev.path.clone(), format_bytes(dev.size)];
            if let Some(fs) = &dev.fstype {
                sub.push(fs.clone());
            }
            if let Some(mp) = dev.primary_mountpoint() {
                sub.push(mp.to_string());
            } else if dev.mountpoints.iter().any(|m| m == "[SWAP]") {
                sub.push("SWAP".into());
            }
            let is_grow = dev.expandable || growable_parts.contains(dev.path.as_str());
            let badge = if system_set.contains(dev.path.as_str()) {
                c.system()
            } else if dev.is_luks() {
                if dev.is_luks_open() {
                    t.luks_open()
                } else {
                    t.luks_locked()
                }
            } else if is_grow {
                t.growable()
            } else if dev.mounted {
                t.mounted()
            } else if dev.mountable {
                t.mountable()
            } else if free_set.contains(dev.path.as_str()) {
                t.free()
            } else if let Some(why) = view.busy.get(&dev.path) {
                busy_reason_label(why, lang)
            } else {
                ""
            };
            let filter_group = if dev.is_luks() {
                "luks"
            } else if is_grow {
                "growable"
            } else if dev.mounted {
                "mounted"
            } else if free_set.contains(dev.path.as_str()) {
                "free"
            } else {
                "other"
            };
            let meta = match (dev.used, dev.available) {
                (Some(used), Some(avail)) => {
                    t.used_free_meta(format_bytes(used), format_bytes(avail))
                }
                _ => dev.kind.clone(),
            };
            rows.push(json!({
                "path": dev.path,
                "title": title,
                "subtitle": sub.join(" · "),
                "badge": badge,
                "tag": dev.kind,
                "meta": meta,
                "filterGroup": filter_group,
            }));
        }
    }
    rows
}

fn raid_rows(arrays: &[MdArray], lang: Lang) -> Vec<Value> {
    let t = L10n(lang);
    arrays
        .iter()
        .take(MAX_ITEMS_IN_UI)
        .map(|a| {
            let counts = match (a.working_disks, a.raid_disks) {
                (Some(w), Some(n)) => t.working_ratio(w, n),
                _ => t.members_count(a.members.len()),
            };
            let sync = a.sync.as_ref().map(|s| {
                let pct = format!("{:.1}%", s.permille as f64 / 10.0);
                match &s.finish {
                    Some(eta) => format!("{} {pct} (ETA {eta})", s.action),
                    None => format!("{} {pct}", s.action),
                }
            });
            let subtitle = match sync {
                Some(ref s) => format!("/dev/{} · {counts} · {s}", a.name),
                None => format!("/dev/{} · {counts}", a.name),
            };
            let badge = if a.degraded() {
                t.degraded().into()
            } else {
                a.state.clone()
            };
            let meta = if a.growable { t.growable() } else { "" };
            json!({
                "name": a.name,
                "title": format!("/dev/{}", a.name),
                "subtitle": subtitle,
                "badge": badge,
                "level": a.level.clone().unwrap_or_else(|| "inactive".into()),
                "meta": meta,
            })
        })
        .collect()
}

fn pool_rows(pools: &[Pool], lang: Lang) -> Vec<Value> {
    let t = L10n(lang);
    pools
        .iter()
        .take(MAX_ITEMS_IN_UI)
        .map(|p| {
            let subtitle = t.pool_alloc_sub(
                format_bytes(p.allocated),
                format_bytes(p.size),
                format_bytes(p.free),
            );
            let meta = if p.scanning {
                t.scanning().into()
            } else {
                t.vdevs_count(p.vdevs.len())
            };
            let tag = p
                .scan
                .as_deref()
                .map(|s| truncate_utf8(s, 48))
                .unwrap_or_default();
            json!({
                "name": p.name,
                "title": p.name,
                "subtitle": subtitle,
                "badge": p.health,
                "tag": tag,
                "meta": meta,
            })
        })
        .collect()
}

pub fn build_view_patch(
    view: &StorageView,
    health: &HealthProbe,
    _user: Option<&str>,
    lang: Lang,
) -> UiActionResult {
    let t = L10n(lang);
    let health_map: HashMap<&str, &DiskHealth> = health
        .disks
        .iter()
        .map(|h| (h.device.as_str(), h))
        .collect();
    let phys_disks: Vec<&BlockDevice> = view.disks.iter().filter(|d| is_physical_disk(d)).collect();
    let total_cap: u64 = phys_disks.iter().map(|d| d.size).sum();
    let mounted_count = view
        .disks
        .iter()
        .flat_map(BlockDevice::walk)
        .filter(|d| d.mounted)
        .count();
    let degraded_raids = view.arrays.iter().filter(|a| a.degraded()).count();
    let degraded_pools = view
        .pools
        .iter()
        .filter(|p| !p.health.eq_ignore_ascii_case("ONLINE"))
        .count();
    let smart_issues = health
        .disks
        .iter()
        .filter(|h| matches!(h.verdict, HealthVerdict::Failing | HealthVerdict::Wearing))
        .count();
    let health_delta = if degraded_raids + degraded_pools > 0 {
        t.degraded_count(degraded_raids + degraded_pools)
    } else if smart_issues > 0 {
        t.smart_warn_count(smart_issues)
    } else {
        t.healthy().into()
    };

    let mut activities = Vec::new();
    for a in &view.arrays {
        if let Some(s) = &a.sync {
            activities.push(format!(
                "/dev/{} {} {:.1}%",
                a.name,
                s.action,
                s.permille as f64 / 10.0
            ));
        }
    }
    for p in &view.pools {
        if p.scanning {
            activities.push(t.activity_zpool_scanning(&p.name));
        }
    }
    for h in &health.disks {
        if let Some(left) = h.testing {
            activities.push(t.activity_smart_testing(&h.device, left));
        }
    }

    let view_json = serde_json::to_string(view).unwrap_or_default();
    let health_json = serde_json::to_string(&health.disks).unwrap_or_default();

    let mdadm_mode = if view.has_tool("mdadm") {
        "ready"
    } else if view.arrays.is_empty() {
        "missing"
    } else {
        "readonly"
    };
    let zpool_mode = if view.has_tool("zpool") {
        "ready"
    } else if view.pools.is_empty() {
        "missing"
    } else {
        "readonly"
    };

    let free_count_text = t.free_count(view.free.len());

    patch_from(json!({
        "unsupportedText": "",
        "smartLocked": health.locked,
        "activityNotice": activities.join(" · "),
        "diskCountText": phys_disks.len().to_string(),
        "totalCapacityText": format_bytes(total_cap),
        "mountedCountText": mounted_count.to_string(),
        "freeCountText": free_count_text,
        "arraysPoolsText": (view.arrays.len() + view.pools.len()).to_string(),
        "healthDeltaText": health_delta,
        "hasMdadm": mdadm_mode,
        "hasZpool": zpool_mode,
        "hasCryptsetup": view.has_tool("cryptsetup"),
        "noFreeDevices": view.free.is_empty(),
        "cannotCreateRaid": view.free.len() < 2,
        "viewJson": view_json,
        "healthJson": health_json,
        "disks": disk_rows(view, &health_map, lang),
        "volumes": volume_rows(view, lang),
        "raidArrays": raid_rows(&view.arrays, lang),
        "zfsPools": pool_rows(&view.pools, lang),
    }))
}

pub fn free_picker_rows(view: &StorageView, selected: &[String], lang: Lang) -> Vec<Value> {
    let t = L10n(lang);
    let selected_set: HashSet<&str> = selected.iter().map(String::as_str).collect();
    let mut blocked: HashSet<&str> = HashSet::new();
    for s in selected {
        if let Some(ov) = view.overlaps.get(s) {
            for b in ov {
                blocked.insert(b.as_str());
            }
        }
    }
    view.free
        .iter()
        .filter_map(|path| {
            let dev = model::find(&view.disks, path)?;
            let is_sel = selected_set.contains(path.as_str());
            let is_blocked = !is_sel && blocked.contains(path.as_str());
            let mut sub = vec![path.clone(), format_bytes(dev.size)];
            if let Some(model) = &dev.model {
                sub.push(model.clone());
            }
            if let Some(fs) = &dev.fstype {
                sub.push(t.existing_fs(fs));
            }
            let badge = if is_blocked {
                t.overlaps_selection()
            } else if is_sel {
                t.selected()
            } else {
                t.free()
            };
            Some(json!({
                "path": path,
                "title": dev.name,
                "subtitle": sub.join(" · "),
                "badge": badge,
                "meta": dev.kind,
                "selected": is_sel,
            }))
        })
        .collect()
}

fn str_field<'a>(payload: &'a Value, key: &str) -> &'a str {
    payload.get(key).and_then(Value::as_str).unwrap_or("")
}

fn bool_field(payload: &Value, key: &str) -> bool {
    payload.get(key).and_then(Value::as_bool).unwrap_or(false)
}

fn str_vec_field(payload: &Value, key: &str) -> Vec<String> {
    payload
        .get(key)
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(String::from)
                .collect()
        })
        .unwrap_or_default()
}

fn parse_cached_view(payload: &Value) -> Option<StorageView> {
    serde_json::from_str::<StorageView>(str_field(payload, "viewJson")).ok()
}

fn parse_cached_health(payload: &Value) -> Vec<DiskHealth> {
    serde_json::from_str::<Vec<DiskHealth>>(str_field(payload, "healthJson")).unwrap_or_default()
}

pub fn handle_open_schedule(payload: &Value, lang: Lang) -> UiActionResult {
    let t = L10n(lang);
    let task_id = str_field(payload, "taskId");
    let Some(task) = Maintenance::from_id(task_id) else {
        return UiActionResult::new().toast(UiTone::Warning, t.unknown_maintenance_task());
    };
    let every = match str_field(payload, "every") {
        "weekly" => "weekly",
        "monthly" => "monthly",
        _ => "off",
    };
    let at_time = {
        let s = str_field(payload, "atTime");
        if s.is_empty() { task.default_at() } else { s }
    };
    let raw_day = str_field(payload, "day").trim();
    let weekday = if every == "weekly" && raw_day.parse::<u8>().is_ok_and(|d| d <= 6) {
        raw_day
    } else {
        "6"
    };
    let monthday = if every == "monthly" && raw_day.parse::<u8>().is_ok_and(|d| (1..=28).contains(&d))
    {
        raw_day
    } else {
        "1"
    };
    patch_from(json!({
        "activeDevice": task.id(),
        "detailTitle": task.localized_label(lang),
        "formLayout": every,
        "formName": at_time,
        "formatLabel": weekday,
        "mountPoint": monthday,
    }))
    .open_sheet("schedule_sheet")
}

/// Tuple describing one host-stored maintenance schedule row:
/// `(id, every, at_time, day, last_run, last_error)`.
pub type ConfiguredSchedule = (String, String, String, u8, Option<String>, Option<String>);

/// Projects host-stored schedule rows onto the fixed set of storage
/// maintenance tasks for UI rendering.
pub fn build_maintenance_rows(configured: &[ConfiguredSchedule], lang: Lang) -> Vec<Value> {
    let t = L10n(lang);
    let c = t.common();
    Maintenance::ALL
        .iter()
        .map(|task| {
            let found = configured.iter().find(|(id, ..)| id == task.id());
            let (every, at_time, day, badge, subtitle, meta) = match found {
                Some((_, every, at_time, day, last_run, last_error)) => {
                    let summary = format_schedule_summary(every, *day, at_time, lang);
                    let meta = match (last_error.as_deref(), last_run.as_deref()) {
                        (Some("sudoNeedsPassword"), _) => t.needs_nopasswd_sudo().to_string(),
                        (Some(err), _) => t.error_inline(truncate_utf8(err, 80)),
                        (None, Some(ts)) => t.last_run(ts.get(..16).unwrap_or(ts)),
                        (None, None) => t.never_run().to_string(),
                    };
                    (
                        every.clone(),
                        at_time.clone(),
                        day.to_string(),
                        if last_error.is_some() {
                            c.failed()
                        } else {
                            t.scheduled()
                        }
                        .to_string(),
                        summary,
                        meta,
                    )
                }
                None => (
                    "off".to_string(),
                    task.default_at().to_string(),
                    "6".to_string(),
                    t.off().to_string(),
                    t.off().to_string(),
                    String::new(),
                ),
            };
            json!({
                "id": task.id(),
                "title": task.localized_label(lang),
                "subtitle": subtitle,
                "badge": badge,
                "meta": meta,
                "every": every,
                "atTime": at_time,
                "day": day,
            })
        })
        .collect()
}

pub fn handle_open_disk(payload: &Value, lang: Lang) -> UiActionResult {
    let t = L10n(lang);
    let c = t.common();
    let path = str_field(payload, "path");
    let Some(view) = parse_cached_view(payload) else {
        return UiActionResult::new().toast(UiTone::Warning, t.refresh_storage_first());
    };
    let Some(disk) = model::find(&view.disks, path) else {
        return UiActionResult::new().toast(UiTone::Warning, t.disk_not_found(path));
    };
    let health_list = parse_cached_health(payload);
    let h = health_list.iter().find(|d| d.device == path);

    let mut lines = vec![
        format!("{}: {}", t.field_path(), disk.path),
        format!("{}: {}", t.field_size(), format_bytes(disk.size)),
    ];
    if let Some(m) = &disk.model {
        lines.push(format!("{}: {m}", t.field_model()));
    }
    if let Some(s) = &disk.serial {
        lines.push(format!("{}: {s}", t.field_serial()));
    }
    if let Some(tran) = &disk.transport {
        lines.push(format!(
            "{}: {} ({})",
            t.field_interface(),
            tran.to_ascii_uppercase(),
            if disk.rotational { "HDD" } else { "SSD" }
        ));
    }
    if let Some(why) = view.busy.get(&disk.path) {
        lines.push(format!("{}: {}", c.status(), busy_reason_label(why, lang)));
    } else {
        lines.push(format!("{}: {}", c.status(), t.free()));
    }
    if let Some(h) = h {
        lines.push(format!("SMART: {}", smart_badge(Some(h), lang)));
        if let Some(hrs) = h.power_on_hours {
            lines.push(format!("{}: {hrs}h", t.field_power_on_hours()));
        }
        if let Some(bad) = h.bad_sectors {
            lines.push(format!("{}: {bad}", t.field_bad_sectors()));
        }
        if let Some(left) = h.testing {
            lines.push(t.self_test_running(left));
        }
    }

    let smart_attrs: Vec<Value> = h
        .map(|h| {
            h.attributes
                .iter()
                .take(200)
                .enumerate()
                .map(|(idx, a)| {
                    json!({
                        "key": format!("{idx}-{}", a.name),
                        "name": match a.id {
                            Some(id) => format!("{id} {}", a.name),
                            None => a.name.clone(),
                        },
                        "value": a.value.map(|v| v.to_string()).unwrap_or_else(|| "-".into()),
                        "thresh": a.thresh.map(|v| v.to_string()).unwrap_or_else(|| "-".into()),
                        "raw": a.raw,
                        "status": if a.failing { "FAIL" } else { "OK" },
                    })
                })
                .collect()
        })
        .unwrap_or_default();

    let smart_tests: Vec<String> = h
        .map(|h| {
            h.tests
                .iter()
                .map(|test| {
                    let kind = if test.long {
                        t.smart_test_long_kind()
                    } else {
                        t.smart_test_short_kind()
                    };
                    match test.hours {
                        Some(hrs) => format!("{kind}: {} @ {hrs}h", test.outcome),
                        None => format!("{kind}: {}", test.outcome),
                    }
                })
                .collect()
        })
        .unwrap_or_default();

    let is_free = !view.busy.contains_key(&disk.path);
    let can_smart = view.has_tool("smartctl") && h.is_none_or(|d| d.supported);
    let can_partition = is_free && view.has_tool("sfdisk") && view.has_tool("wipefs");
    let can_format = is_free
        && view.has_tool("wipefs")
        && (view.has_tool("mkfs.ext4")
            || view.has_tool("mkfs.xfs")
            || view.has_tool("mkfs.btrfs"));

    patch_from(json!({
        "activeDevice": disk.path,
        "detailTitle": disk.name,
        "detailSummary": lines.join("\n"),
        "detailCanSmart": can_smart,
        "detailCanPartition": can_partition,
        "detailCanFormat": can_format,
        "hasSmartAttrs": !smart_attrs.is_empty(),
        "smartAttrs": smart_attrs,
        "hasSmartTests": !smart_tests.is_empty(),
        "smartTests": smart_tests,
    }))
    .open_sheet("disk_detail")
}

pub fn handle_open_volume(payload: &Value, lang: Lang) -> UiActionResult {
    let t = L10n(lang);
    let c = t.common();
    let path = str_field(payload, "path");
    let Some(view) = parse_cached_view(payload) else {
        return UiActionResult::new().toast(UiTone::Warning, t.refresh_storage_first());
    };
    let Some(dev) = model::find(&view.disks, path) else {
        return UiActionResult::new().toast(UiTone::Warning, t.volume_not_found(path));
    };

    let mut lines = vec![
        format!("{}: {}", t.field_path(), dev.path),
        format!(
            "{}: {} · {}: {}",
            c.type_label(),
            dev.kind,
            t.field_size(),
            format_bytes(dev.size)
        ),
    ];
    if let Some(fs) = &dev.fstype {
        lines.push(format!("{}: {fs}", t.field_filesystem()));
    }
    if let Some(label) = &dev.label {
        lines.push(format!("{}: {label}", t.field_label()));
    }
    if let Some(uuid) = &dev.uuid {
        lines.push(format!("UUID: {uuid}"));
    }
    if !dev.mountpoints.is_empty() {
        lines.push(format!(
            "{}: {}",
            t.field_mountpoints(),
            dev.mountpoints.join(", ")
        ));
    }
    if let (Some(used), Some(avail)) = (dev.used, dev.available) {
        lines.push(t.volume_usage_line(format_bytes(used), format_bytes(avail)));
    }
    if let Some(why) = view.busy.get(&dev.path) {
        lines.push(format!("{}: {}", c.state(), busy_reason_label(why, lang)));
    }

    let is_system = view.system.iter().any(|s| s == &dev.path);
    let can_mount = dev.mountable;
    let can_unmount = dev.mounted && !is_system;
    let can_unlock = dev.is_luks() && !dev.is_luks_open() && view.has_tool("cryptsetup");
    let can_lock = dev.is_luks_open()
        && view.has_tool("cryptsetup")
        && dev.walk().iter().all(|c| c.mountpoints.is_empty());
    let can_grow_part =
        view.growable_partitions.iter().any(|p| p == &dev.path) && view.has_tool("sfdisk");
    let can_expand_fs = dev.expandable;
    let is_free = !view.busy.contains_key(&dev.path);
    let can_format = is_free
        && view.has_tool("wipefs")
        && (view.has_tool("mkfs.ext4")
            || view.has_tool("mkfs.xfs")
            || view.has_tool("mkfs.btrfs"));

    patch_from(json!({
        "activeDevice": dev.path,
        "detailTitle": dev.name,
        "detailSummary": lines.join("\n"),
        "mountPoint": dev.primary_mountpoint().unwrap_or(""),
        "volCanMount": can_mount,
        "volCanUnmount": can_unmount,
        "volCanUnlock": can_unlock,
        "volCanLock": can_lock,
        "volCanGrowPart": can_grow_part,
        "volCanExpandFs": can_expand_fs,
        "detailCanFormat": can_format,
    }))
    .open_sheet("volume_detail")
}

pub fn handle_open_mount(payload: &Value) -> UiActionResult {
    let device = str_field(payload, "activeDevice");
    let suggested = parse_cached_view(payload)
        .and_then(|v| model::find(&v.disks, device).map(suggest_mountpoint))
        .unwrap_or_else(|| "/mnt/data".into());
    patch_from(json!({
        "activeDevice": device,
        "mountPoint": suggested,
        "mountPersist": true,
        "mountOwn": false,
    }))
    .close_sheet()
    .open_sheet("mount_sheet")
}

pub fn handle_open_format(payload: &Value) -> UiActionResult {
    let device = str_field(payload, "activeDevice");
    let default_fs = parse_cached_view(payload)
        .map(|v| {
            if v.has_tool("mkfs.ext4") {
                "ext4"
            } else if v.has_tool("mkfs.xfs") {
                "xfs"
            } else {
                "btrfs"
            }
        })
        .unwrap_or("ext4");
    patch_from(json!({
        "activeDevice": device,
        "formatFs": default_fs,
        "formatLabel": "",
        "formatEncrypt": false,
        "secretPass": "",
        "secretPassConfirm": "",
    }))
    .close_sheet()
    .open_sheet("format_sheet")
}

pub fn handle_open_unlock(payload: &Value) -> UiActionResult {
    let device = str_field(payload, "activeDevice");
    patch_from(json!({
        "activeDevice": device,
        "secretPass": "",
    }))
    .close_sheet()
    .open_sheet("unlock_sheet")
}

pub fn handle_open_raid(payload: &Value, lang: Lang) -> UiActionResult {
    let t = L10n(lang);
    let c = t.common();
    let name = str_field(payload, "name");
    let Some(view) = parse_cached_view(payload) else {
        return UiActionResult::new().toast(UiTone::Warning, t.refresh_storage_first());
    };
    let Some(array) = view.arrays.iter().find(|a| a.name == name) else {
        return UiActionResult::new().toast(UiTone::Warning, t.array_not_found(name));
    };

    let mut lines = vec![
        format!("{}: /dev/{}", t.field_array(), array.name),
        format!(
            "{}: {} · {}: {}",
            t.field_level(),
            array.level.as_deref().unwrap_or("inactive"),
            c.state(),
            array.state
        ),
    ];
    if let (Some(w), Some(n)) = (array.working_disks, array.raid_disks) {
        lines.push(t.raid_disks_working_line(w, n));
    }
    if let Some(s) = &array.sync {
        let pct = format!("{:.1}%", s.permille as f64 / 10.0);
        let sync_lbl = t.field_sync();
        lines.push(match &s.finish {
            Some(eta) => format!("{sync_lbl}: {} {pct} (ETA {eta})", s.action),
            None => format!("{sync_lbl}: {} {pct}", s.action),
        });
    }
    if let Some(dev) = model::find(&view.disks, &format!("/dev/{}", array.name)) {
        lines.push(format!("{}: {}", t.field_size(), format_bytes(dev.size)));
        if let Some(fs) = &dev.fstype {
            lines.push(format!("{}: {fs}", t.field_filesystem()));
        }
        if let Some(mp) = dev.primary_mountpoint() {
            lines.push(format!("{}: {mp}", t.field_mounted_at()));
        }
    }

    let member_rows: Vec<Value> = array
        .members
        .iter()
        .map(|m| {
            let path = format!("/dev/{}", m.name);
            let badge = if m.faulty {
                t.faulty()
            } else if m.spare {
                t.spare()
            } else {
                t.working()
            };
            json!({
                "name": m.name,
                "path": path,
                "title": m.name,
                "subtitle": path,
                "badge": badge,
            })
        })
        .collect();

    patch_from(json!({
        "activeArray": array.name,
        "detailSummary": lines.join("\n"),
        "detailRows": member_rows,
        "detailCanSmart": array.growable,
    }))
    .open_sheet("raid_detail")
}

pub fn handle_open_create_raid(payload: &Value, lang: Lang) -> UiActionResult {
    let t = L10n(lang);
    let Some(view) = parse_cached_view(payload) else {
        return UiActionResult::new().toast(UiTone::Warning, t.refresh_storage_first());
    };
    let rows = free_picker_rows(&view, &[], lang);
    patch_from(json!({
        "formName": view.next_md,
        "formLayout": "1",
        "selectedDevices": [],
        "selectedSummary": t.zero_selected(),
        "pickerRows": rows,
    }))
    .open_sheet("create_raid_sheet")
}

pub fn handle_open_pool(payload: &Value, lang: Lang) -> UiActionResult {
    let t = L10n(lang);
    let c = t.common();
    let name = str_field(payload, "name");
    let Some(view) = parse_cached_view(payload) else {
        return UiActionResult::new().toast(UiTone::Warning, t.refresh_storage_first());
    };
    let Some(pool) = view.pools.iter().find(|p| p.name == name) else {
        return UiActionResult::new().toast(UiTone::Warning, t.pool_not_found(name));
    };

    let mut lines = vec![
        format!("{}: {} ({})", t.field_pool(), pool.name, pool.health),
        t.pool_capacity_line(
            format_bytes(pool.allocated),
            format_bytes(pool.size),
            format_bytes(pool.free),
        ),
    ];
    if let Some(scan) = &pool.scan {
        lines.push(format!("{}: {scan}", t.field_scan()));
    }

    let vdev_rows: Vec<Value> = pool
        .vdevs
        .iter()
        .enumerate()
        .map(|(i, v)| {
            let indent = "  ".repeat(v.depth as usize);
            let title = format!("{indent}{}", v.name);
            let mut sub_parts = Vec::new();
            if let Some(sec) = &v.section {
                sub_parts.push(sec.clone());
            }
            if v.errors > 0 {
                sub_parts.push(t.errors_count(v.errors));
            }
            let act_hint = [
                v.actions.replace.then_some(t.vdev_action_replace()),
                v.actions.attach.then_some(t.vdev_action_attach()),
                v.actions.remove.then_some(t.vdev_action_remove()),
                v.actions.online.then_some(t.vdev_action_online()),
            ]
            .into_iter()
            .flatten()
            .collect::<Vec<_>>()
            .join(", ");
            let summary = format!(
                "{}: {}\nVdev: {}\n{}: {}\n{}: {}{}",
                t.field_pool(),
                pool.name,
                v.name,
                c.state(),
                v.state,
                t.field_errors(),
                v.errors,
                v.section
                    .as_deref()
                    .map(|s| format!("\n{}: {s}", t.field_section()))
                    .unwrap_or_default()
            );
            json!({
                "key": format!("{i}-{}", v.name),
                "name": v.name,
                "title": title,
                "subtitle": sub_parts.join(" · "),
                "badge": v.state,
                "tag": v.section.clone().unwrap_or_default(),
                "meta": act_hint,
                "canReplace": v.actions.replace,
                "canAttach": v.actions.attach,
                "canRemove": v.actions.remove,
                "canOnline": v.actions.online,
                "summary": summary,
            })
        })
        .collect();

    patch_from(json!({
        "activePool": pool.name,
        "detailSummary": lines.join("\n"),
        "detailRows": vdev_rows,
    }))
    .open_sheet("pool_detail")
}

pub fn handle_open_vdev(payload: &Value, lang: Lang) -> UiActionResult {
    let t = L10n(lang);
    let vdev = str_field(payload, "vdev");
    let can_replace = bool_field(payload, "canReplace");
    let can_attach = bool_field(payload, "canAttach");
    let can_remove = bool_field(payload, "canRemove");
    let can_online = bool_field(payload, "canOnline");
    if !(can_replace || can_attach || can_remove || can_online) {
        return UiActionResult::new().toast(UiTone::Neutral, t.no_direct_device_actions(vdev));
    }
    patch_from(json!({
        "activePool": str_field(payload, "activePool"),
        "activeVdev": vdev,
        "detailSummary": str_field(payload, "summary"),
        "volCanMount": can_replace,
        "volCanUnmount": can_attach,
        "volCanLock": can_remove,
        "volCanUnlock": can_online,
    }))
    .close_sheet()
    .open_sheet("vdev_detail")
}

pub fn handle_open_pool_form(payload: &Value, lang: Lang) -> UiActionResult {
    let t = L10n(lang);
    let mode = str_field(payload, "mode");
    let from_sheet = bool_field(payload, "fromSheet");
    let Some(view) = parse_cached_view(payload) else {
        return UiActionResult::new().toast(UiTone::Warning, t.refresh_storage_first());
    };
    let title = if mode == "add_vdev" {
        t.title_add_vdev_to_pool(str_field(payload, "activePool"))
    } else {
        t.create_zfs_pool_title().into()
    };
    let rows = free_picker_rows(&view, &[], lang);
    let mut res = patch_from(json!({
        "pickMode": mode,
        "pickTitle": title,
        "formName": "",
        "formLayout": "mirror",
        "selectedDevices": [],
        "selectedSummary": t.zero_selected(),
        "pickerRows": rows,
    }));
    if from_sheet {
        res = res.close_sheet();
    }
    res.open_sheet("pool_vdev_sheet")
}

pub fn handle_open_pick_device(payload: &Value, lang: Lang) -> UiActionResult {
    let t = L10n(lang);
    let mode = str_field(payload, "mode");
    let Some(view) = parse_cached_view(payload) else {
        return UiActionResult::new().toast(UiTone::Warning, t.refresh_storage_first());
    };
    let arr = str_field(payload, "activeArray");
    let pool = str_field(payload, "activePool");
    let vdev = str_field(payload, "activeVdev");
    let title = match mode {
        "add_to_raid" => t.title_add_device_to_raid(arr),
        "grow_raid" => t.title_grow_raid(arr),
        "add_spare" => t.title_add_spare_to_pool(pool),
        "replace_in_pool" => t.title_replace_in_pool(vdev, pool),
        "attach_to_pool" => t.title_attach_mirror_in_pool(vdev, pool),
        _ => t.select_device().into(),
    };
    let rows = free_picker_rows(&view, &[], lang);
    patch_from(json!({
        "pickMode": mode,
        "pickTitle": title,
        "pickerRows": rows,
    }))
    .close_sheet()
    .open_sheet("pick_device_sheet")
}

pub fn handle_toggle_device(payload: &Value, lang: Lang) -> UiActionResult {
    let t = L10n(lang);
    let path = str_field(payload, "path").to_string();
    let mut selected = str_vec_field(payload, "selectedDevices");
    let Some(view) = parse_cached_view(payload) else {
        return UiActionResult::new();
    };
    let checked = payload
        .get("__value")
        .and_then(Value::as_bool)
        .unwrap_or_else(|| !selected.contains(&path));

    if checked {
        if let Some(ov) = view.overlaps.get(&path)
            && selected.iter().any(|s| ov.contains(s))
        {
            return patch_from(json!({
                "pickerRows": free_picker_rows(&view, &selected, lang),
            }))
            .toast(UiTone::Warning, t.overlaps_already_selected(&path));
        }
        if !selected.contains(&path) {
            selected.push(path);
        }
    } else {
        selected.retain(|s| s != &path);
    }

    let summary = if selected.is_empty() {
        t.zero_selected().into()
    } else {
        t.selected_summary(selected.len(), selected.join(", "))
    };
    let rows = free_picker_rows(&view, &selected, lang);
    patch_from(json!({
        "selectedDevices": selected,
        "selectedSummary": summary,
        "pickerRows": rows,
    }))
}

pub fn handle_prepare_confirm(payload: &Value, lang: Lang) -> UiActionResult {
    let t = L10n(lang);
    let op = str_field(payload, "op");
    let (action, title, detail, expected, keep_pass): (
        StorageAction,
        String,
        String,
        String,
        bool,
    ) = match op {
        "partition" => {
            let device = str_field(payload, "activeDevice").to_string();
            let title = t.confirm_partition_title(&device);
            let detail = t.confirm_partition_detail(&device);
            (
                StorageAction::Partition {
                    device: device.clone(),
                },
                title,
                detail,
                device,
                false,
            )
        }
        "format" => {
            let device = str_field(payload, "activeDevice").to_string();
            let fstype = str_field(payload, "formatFs").to_string();
            let raw_label = str_field(payload, "formatLabel").trim().to_string();
            let label = (!raw_label.is_empty()).then_some(raw_label);
            let encrypt = bool_field(payload, "formatEncrypt");
            if encrypt {
                let p1 = str_field(payload, "secretPass");
                let p2 = str_field(payload, "secretPassConfirm");
                if !model::passphrase_ok(p1) {
                    return UiActionResult::new().toast(
                        UiTone::Danger,
                        model::StorageError::InvalidPassphrase.localized(lang),
                    );
                }
                if p1 != p2 {
                    return UiActionResult::new()
                        .toast(UiTone::Danger, t.luks_passphrases_mismatch());
                }
            }
            let detail = format!(
                "{}: {device}\n{}: {fstype}{}{}",
                t.field_device(),
                t.field_filesystem(),
                label
                    .as_deref()
                    .map(|l| format!("\n{}: {l}", t.field_label()))
                    .unwrap_or_default(),
                if encrypt {
                    format!("\n{}: LUKS2", t.field_encryption())
                } else {
                    String::new()
                }
            );
            let title = t.confirm_format_title(&device);
            (
                StorageAction::Format {
                    device: device.clone(),
                    fstype,
                    label,
                    encrypt,
                },
                title,
                detail,
                device,
                encrypt,
            )
        }
        "create_raid" => {
            let name = str_field(payload, "formName").trim().to_string();
            let level: u8 = str_field(payload, "formLayout").parse().unwrap_or(1);
            let devices = str_vec_field(payload, "selectedDevices");
            let detail = format!(
                "{}: /dev/{name}\n{}: RAID {level}\n{} ({}): {}",
                t.field_array(),
                t.field_level(),
                t.field_devices(),
                devices.len(),
                devices.join(", ")
            );
            let title = t.confirm_create_raid_title(level, &name);
            (
                StorageAction::CreateRaid {
                    name: name.clone(),
                    level,
                    devices,
                },
                title,
                detail,
                name,
                false,
            )
        }
        "delete_raid" => {
            let array = str_field(payload, "activeArray").to_string();
            let title = t.confirm_delete_raid_title(&array);
            let detail = t.confirm_delete_raid_detail(&array);
            (
                StorageAction::DeleteRaid {
                    array: array.clone(),
                },
                title,
                detail,
                array,
                false,
            )
        }
        "remove_from_raid" => {
            let array = str_field(payload, "activeArray").to_string();
            let device = str_field(payload, "device").to_string();
            let expected = device.rsplit('/').next().unwrap_or(&device).to_string();
            let title = t.confirm_remove_from_raid_title(&device, &array);
            let detail = t.confirm_remove_from_raid_detail(&device, &array);
            (
                StorageAction::RemoveFromRaid {
                    array: array.clone(),
                    device: device.clone(),
                },
                title,
                detail,
                expected,
                false,
            )
        }
        "destroy_pool" => {
            let name = str_field(payload, "activePool").to_string();
            let title = t.confirm_destroy_pool_title(&name);
            let detail = t.confirm_destroy_pool_detail(&name);
            (
                StorageAction::DestroyPool { name: name.clone() },
                title,
                detail,
                name,
                false,
            )
        }
        "pool_vdev" => {
            let mode = str_field(payload, "pickMode");
            let layout = str_field(payload, "formLayout").to_string();
            let devices = str_vec_field(payload, "selectedDevices");
            if mode == "add_vdev" {
                let name = str_field(payload, "activePool").to_string();
                let detail = format!(
                    "{}: {name}\n{}: {layout}\n{} ({}): {}",
                    t.field_pool(),
                    t.field_new_vdev_layout(),
                    t.field_devices(),
                    devices.len(),
                    devices.join(", ")
                );
                let title = t.confirm_add_vdev_title(&name);
                (
                    StorageAction::AddToPool {
                        name: name.clone(),
                        layout,
                        devices,
                    },
                    title,
                    detail,
                    name,
                    false,
                )
            } else {
                let name = str_field(payload, "formName").trim().to_string();
                let detail = format!(
                    "{}: {name}\n{}: {layout}\n{} ({}): {}",
                    t.field_pool(),
                    t.field_layout(),
                    t.field_devices(),
                    devices.len(),
                    devices.join(", ")
                );
                let title = t.confirm_create_pool_title(&name);
                (
                    StorageAction::CreatePool {
                        name: name.clone(),
                        layout,
                        devices,
                    },
                    title,
                    detail,
                    name,
                    false,
                )
            }
        }
        "picked_device" => {
            let mode = str_field(payload, "pickMode");
            let device = str_field(payload, "device").to_string();
            match mode {
                "add_to_raid" => {
                    let array = str_field(payload, "activeArray").to_string();
                    let title = t.confirm_add_to_raid_title(&device, &array);
                    let detail = t.confirm_add_to_raid_detail(&device, &array);
                    (
                        StorageAction::AddToRaid {
                            array: array.clone(),
                            device: device.clone(),
                        },
                        title,
                        detail,
                        device,
                        false,
                    )
                }
                "grow_raid" => {
                    let array = str_field(payload, "activeArray").to_string();
                    let title = t.confirm_grow_raid_title(&array, &device);
                    let detail = t.confirm_grow_raid_detail(&device, &array);
                    (
                        StorageAction::GrowRaid {
                            array: array.clone(),
                            device: device.clone(),
                        },
                        title,
                        detail,
                        device,
                        false,
                    )
                }
                "add_spare" => {
                    let name = str_field(payload, "activePool").to_string();
                    let title = t.confirm_add_spare_title(&device, &name);
                    let detail = t.confirm_add_spare_detail(&device, &name);
                    (
                        StorageAction::AddSpare {
                            name: name.clone(),
                            devices: vec![device.clone()],
                        },
                        title,
                        detail,
                        device,
                        false,
                    )
                }
                "replace_in_pool" => {
                    let name = str_field(payload, "activePool").to_string();
                    let old = str_field(payload, "activeVdev").to_string();
                    let title = t.confirm_replace_in_pool_title(&old, &device, &name);
                    let detail = t.confirm_replace_in_pool_detail(&device, &old, &name);
                    (
                        StorageAction::ReplaceInPool {
                            name: name.clone(),
                            old: old.clone(),
                            new: device.clone(),
                        },
                        title,
                        detail,
                        device,
                        false,
                    )
                }
                "attach_to_pool" => {
                    let name = str_field(payload, "activePool").to_string();
                    let existing = str_field(payload, "activeVdev").to_string();
                    let title = t.confirm_attach_to_pool_title(&device, &existing, &name);
                    let detail = t.confirm_attach_to_pool_detail(&device, &existing, &name);
                    (
                        StorageAction::AttachToPool {
                            name: name.clone(),
                            existing: existing.clone(),
                            new: device.clone(),
                        },
                        title,
                        detail,
                        device,
                        false,
                    )
                }
                _ => {
                    return UiActionResult::new().toast(UiTone::Danger, t.unknown_operation());
                }
            }
        }
        _ => {
            return UiActionResult::new().toast(UiTone::Danger, t.unknown_operation());
        }
    };

    if let Err(err) = action.validate() {
        return UiActionResult::new().toast(UiTone::Danger, err.localized(lang));
    }
    let Ok(action_json) = serde_json::to_string(&action) else {
        return UiActionResult::new().toast(UiTone::Danger, t.failed_to_encode_action());
    };

    let mut patch = json!({
        "confirmTitle": title,
        "confirmDetail": detail,
        "confirmExpected": expected,
        "confirmInput": "",
        "confirmActionJson": action_json,
        "secretPassConfirm": "",
    });
    if !keep_pass {
        patch["secretPass"] = json!("");
    }
    patch_from(patch)
        .close_sheet()
        .open_sheet("confirm_action")
}

pub fn expected_confirm_for_action(action: &StorageAction) -> Option<String> {
    match action {
        StorageAction::Partition { device } | StorageAction::Format { device, .. } => {
            Some(device.clone())
        }
        StorageAction::CreateRaid { name, .. } => Some(name.clone()),
        StorageAction::DeleteRaid { array } => Some(array.clone()),
        StorageAction::RemoveFromRaid { device, .. } => {
            Some(device.rsplit('/').next().unwrap_or(device).to_string())
        }
        StorageAction::DestroyPool { name }
        | StorageAction::CreatePool { name, .. }
        | StorageAction::AddToPool { name, .. } => Some(name.clone()),
        StorageAction::AddToRaid { device, .. } | StorageAction::GrowRaid { device, .. } => {
            Some(device.clone())
        }
        StorageAction::AddSpare { devices, .. } => devices.first().cloned(),
        StorageAction::ReplaceInPool { new, .. } | StorageAction::AttachToPool { new, .. } => {
            Some(new.clone())
        }
        _ => None,
    }
}

pub fn action_success_message(action: &StorageAction, lang: Lang) -> String {
    let t = L10n(lang);
    match action {
        StorageAction::Partition { device } => t.success_partition(device),
        StorageAction::Format { device, fstype, .. } => t.success_format(device, fstype),
        StorageAction::Mount {
            device, mountpoint, ..
        } => t.success_mount(device, mountpoint),
        StorageAction::Unmount { mountpoint } => t.success_unmount(mountpoint),
        StorageAction::CreateRaid { name, .. } => t.success_create_raid(name),
        StorageAction::AddToRaid { array, device } => t.success_add_to_raid(device, array),
        StorageAction::RemoveFromRaid { array, device } => {
            t.success_remove_from_raid(device, array)
        }
        StorageAction::DeleteRaid { array } => t.success_delete_raid(array),
        StorageAction::CreatePool { name, .. } => t.success_create_pool(name),
        StorageAction::ScrubPool { name } => t.success_scrub_pool(name),
        StorageAction::DestroyPool { name } => t.success_destroy_pool(name),
        StorageAction::SmartTest { device, long } => {
            if *long {
                t.success_smart_test_long(device)
            } else {
                t.success_smart_test_short(device)
            }
        }
        StorageAction::GrowRaid { array, device } => t.success_grow_raid(array, device),
        StorageAction::ExpandFilesystem { device } => t.success_expand_fs(device),
        StorageAction::AddToPool { name, .. } => t.success_add_to_pool(name),
        StorageAction::ReplaceInPool { name, old, new } => t.success_replace_in_pool(old, new, name),
        StorageAction::AttachToPool {
            name,
            existing,
            new,
        } => t.success_attach_to_pool(new, existing, name),
        StorageAction::AddSpare { name, .. } => t.success_add_spare(name),
        StorageAction::RemoveFromPool { name, device } => t.success_remove_from_pool(device, name),
        StorageAction::OnlineInPool { name, device } => t.success_online_in_pool(device, name),
        StorageAction::GrowPartition { device } => t.success_grow_partition(device),
        StorageAction::Unlock { device } => t.success_unlock(device),
        StorageAction::Lock { device } => t.success_lock(device),
    }
}

/// Summarizes Linux `/proc/diskstats` across whole block devices (excluding
/// loop/ram/dm partitions) into `(block_device_count, total_inflight_io)`.
pub fn parse_proc_diskstats_summary(raw: &str) -> (u64, u64) {
    const PREFIXES: &[&str] = &["sd", "hd", "vd", "nvme", "mmcblk", "xvd", "md"];
    let mut rows: Vec<(&str, u64)> = Vec::new();
    for line in raw.lines() {
        let cols: Vec<&str> = line.split_whitespace().collect();
        // Format: major minor name rd_ios rd_merges rd_sectors rd_ticks wr_ios wr_merges wr_sectors wr_ticks ios_in_prog ...
        if cols.len() < 12 {
            continue;
        }
        let name = cols[2];
        if !PREFIXES.iter().any(|p| name.starts_with(p)) {
            continue;
        }
        let inflight = cols[11].parse::<u64>().unwrap_or(0);
        rows.push((name, inflight));
    }
    let all_names: Vec<&str> = rows.iter().map(|(n, _)| *n).collect();
    let mut devices = 0u64;
    let mut total_inflight = 0u64;
    for (dev, inflight) in rows {
        let is_partition = all_names.iter().any(|parent| {
            if parent.len() >= dev.len() || !dev.starts_with(parent) {
                return false;
            }
            let suffix = &dev[parent.len()..];
            // Linux inserts `p` before partition numbers when the parent device
            // name ends in a digit (e.g. `nvme0n1p1`, `md0p1`, `mmcblk0p1`);
            // bare numeric suffixes apply only to letter-ending parents (`sda1`).
            let ends_with_digit = parent.as_bytes().last().is_some_and(u8::is_ascii_digit);
            let digits = if ends_with_digit {
                let Some(rest) = suffix.strip_prefix('p') else {
                    return false;
                };
                rest
            } else {
                suffix
            };
            !digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit())
        });
        if !is_partition {
            devices += 1;
            total_inflight = total_inflight.saturating_add(inflight);
        }
    }
    (devices, total_inflight)
}

#[cfg(target_arch = "wasm32")]
mod wasm_entry {
    use super::*;

    wit_bindgen::generate!({
        world: "serverbox:storage/storage@0.1.0",
        path: [
            "../../crates/sbm_app_runtime/wit",
            "../../crates/sbm_app_runtime/wit-monitor",
            "wit",
        ],
        generate_all,
    });

    use exports::serverbox::storage::api;
    use exports::sbm::app::{probes, ui};
    use exports::sbm::monitor::background;
    use sbm::app::{metrics, root, shell};
    use sbm::app::types::{Error, Os};
    use sbm::monitor::{notify, schedule};

    sbm_plugin_sdk::define_store!(mod kv, super::sbm::app::store, super::sbm::app::types::Error);

    const WATCH_BUCKET: &str = "watch";
    const ARRAYS_POOLS_STATE_KEY: &str = "arrays_pools_state";
    const SMART_STATE_KEY: &str = "smart_state";
    const SMART_READING_KEY: &str = "last_smart_reading";
    const SMART_SEQ_KEY: &str = "smart_reading_seq";

    #[derive(serde::Serialize, serde::Deserialize)]
    struct CachedSmartReading {
        seq: u64,
        disks: Vec<DiskHealth>,
    }

    fn load_arrays_pools_state() -> ArraysPoolsWatchState {
        kv::bucket(WATCH_BUCKET)
            .get_json(ARRAYS_POOLS_STATE_KEY)
            .ok()
            .flatten()
            .unwrap_or_default()
    }

    fn save_arrays_pools_state(state: &ArraysPoolsWatchState) {
        let _ = kv::bucket(WATCH_BUCKET).set_json(ARRAYS_POOLS_STATE_KEY, state);
    }

    fn load_smart_state() -> SmartWatchState {
        kv::bucket(WATCH_BUCKET)
            .get_json(SMART_STATE_KEY)
            .ok()
            .flatten()
            .unwrap_or_default()
    }

    fn save_smart_state(state: &SmartWatchState) {
        let _ = kv::bucket(WATCH_BUCKET).set_json(SMART_STATE_KEY, state);
    }

    fn read_smart_seq_counter() -> u64 {
        kv::bucket(WATCH_BUCKET)
            .get_string(SMART_SEQ_KEY)
            .ok()
            .flatten()
            .and_then(|s| s.parse::<u64>().ok())
            .unwrap_or(0)
    }

    fn cache_smart_reading(disks: &[DiskHealth]) {
        if disks.is_empty() {
            return;
        }
        let bucket = kv::bucket(WATCH_BUCKET);
        // Keep the monotonic sequence counter independent of the cached
        // reading's TTL so expiry never resets seq back to 1.
        let cached_seq = bucket
            .get_json::<CachedSmartReading>(SMART_READING_KEY)
            .ok()
            .flatten()
            .map_or(0, |prev| prev.seq);
        let next_seq = read_smart_seq_counter().max(cached_seq).saturating_add(1);
        let _ = bucket.set_string(SMART_SEQ_KEY, &next_seq.to_string());
        let entry = CachedSmartReading {
            seq: next_seq,
            disks: disks.to_vec(),
        };
        let _ = bucket.set_json_ttl(SMART_READING_KEY, &entry, 7200);
    }

    /// Dispatches [pending] notices and retains any that the host rejected
    /// (e.g. transient rate limit) for retry on the next watch tick.
    fn flush_pending_notices(pending: &mut Vec<WatchNotice>) {
        let mut retained = Vec::new();
        for n in pending.drain(..) {
            let level = match n.level {
                WatchLevel::Info => notify::Severity::Info,
                WatchLevel::Warning => notify::Severity::Warning,
                WatchLevel::Critical => notify::Severity::Critical,
            };
            let sent = notify::send(&notify::Notice {
                key: n.key.clone(),
                level,
                subject: n.subject.clone(),
                body: n.body.clone(),
                kind: Some(n.kind.clone()),
                params_json: Some(n.params.to_string()),
                push: n.push,
            });
            if sent.is_err() {
                retained.push(n);
            }
        }
        *pending = retained;
    }

    fn cadence_parts(c: &schedule::Cadence) -> (String, String, u8) {
        match c {
            schedule::Cadence::Weekly(w) => (
                "weekly".into(),
                format!("{:02}:{:02}", w.hour, w.minute),
                w.weekday,
            ),
            schedule::Cadence::Monthly(m) => (
                "monthly".into(),
                format!("{:02}:{:02}", m.hour, m.minute),
                m.day,
            ),
        }
    }

    fn parse_hhmm(raw: &str) -> Option<(u8, u8)> {
        let (h, m) = raw.split_once(':')?;
        let hour = h.parse::<u8>().ok()?;
        let minute = m.parse::<u8>().ok()?;
        if hour > 23 || minute > 59 {
            return None;
        }
        Some((hour, minute))
    }

    fn load_maintenance_rows(lang: Lang) -> Vec<Value> {
        let Ok(rows) = schedule::list_tasks() else {
            return Vec::new();
        };
        map_maintenance_rows(rows, lang)
    }

    fn map_maintenance_rows(rows: Vec<schedule::TaskSchedule>, lang: Lang) -> Vec<Value> {
        let mapped: Vec<ConfiguredSchedule> = rows
            .into_iter()
            .map(|r| {
                let (every, at_time, day) = cadence_parts(&r.cadence);
                (r.task_id, every, at_time, day, r.last_run, r.last_error)
            })
            .collect();
        build_maintenance_rows(&mapped, lang)
    }

    fn error_code_string(err: &Error) -> String {
        match err {
            Error::PermissionDenied(m) if !m.is_empty() => m.clone(),
            Error::PermissionDenied(_) => "permissionDenied".into(),
            Error::DeadlineExceeded => "timedOut".into(),
            Error::Cancelled => "cancelled".into(),
            Error::InvalidArgument(m)
            | Error::NotFound(m)
            | Error::AlreadyExists(m)
            | Error::FailedPrecondition(m)
            | Error::ResourceExhausted(m)
            | Error::Unimplemented(m)
            | Error::Unavailable(m)
            | Error::Internal(m) => {
                if m.is_empty() { "failed".into() } else { m.clone() }
            }
        }
    }

    fn stderr_failure_reason(stderr: &str) -> String {
        let lower = stderr.to_ascii_lowercase();
        if lower.contains("a password is required")
            || lower.contains("sorry, try again")
            || lower.contains("incorrect password")
            || lower.contains("no tty present")
        {
            return "sudoNeedsPassword".into();
        }
        stderr
            .lines()
            .rev()
            .find(|l| !l.trim().is_empty())
            .unwrap_or("failed")
            .trim()
            .chars()
            .take(200)
            .collect()
    }

    struct StoragePlugin;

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

    fn exec_root_shell_stdin(cmd: &str, stdin: &[u8]) -> Result<CmdOut, Error> {
        let mut buf = stdin.to_vec();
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
        let out = exec_shell(&model::probe_script())?;
        Ok(model::parse_probe(&out.stdout))
    }

    fn probe_health_non_root(view: &StorageView) -> HealthProbe {
        if !view.has_tool("smartctl") {
            return HealthProbe {
                disks: Vec::new(),
                locked: false,
            };
        }
        match exec_shell(model::HEALTH_COMMAND) {
            Ok(out) => model::parse_health_probe(&out.stdout),
            Err(_) => HealthProbe {
                disks: Vec::new(),
                locked: true,
            },
        }
    }

    const MAX_SMART_METRIC_DISKS: usize = 32;
    const MAX_METRIC_LABEL_BYTES: usize = 64;

    use sbm_plugin_sdk::text::truncate_utf8 as truncate_label_utf8;

    fn build_smart_metric_samples(probe: &HealthProbe) -> Vec<metrics::MetricSample> {
        if probe.disks.is_empty() {
            return Vec::new();
        }
        let mut samples = Vec::new();
        let mut healthy = 0u64;
        let mut warning = 0u64;
        let mut failed = 0u64;
        let mut max_temp: Option<f64> = None;
        let mut per_disk_temps: Vec<(String, f64)> = Vec::new();
        for disk in &probe.disks {
            match disk.verdict {
                HealthVerdict::Healthy => healthy += 1,
                HealthVerdict::Wearing => warning += 1,
                HealthVerdict::Failing => failed += 1,
                HealthVerdict::Asleep | HealthVerdict::Unsupported => {}
            }
            if let Some(t) = disk.temperature.filter(|t| t.is_finite()) {
                max_temp = Some(max_temp.map_or(t, |m| m.max(t)));
                let raw_dev = disk.device.rsplit('/').next().unwrap_or(&disk.device);
                let dev = truncate_label_utf8(raw_dev, MAX_METRIC_LABEL_BYTES);
                if !dev.is_empty() {
                    per_disk_temps.push((dev, t));
                }
            }
        }
        // Keep hottest drives first within the metric batch budget.
        per_disk_temps.sort_by(|a, b| b.1.total_cmp(&a.1));
        for (dev, t) in per_disk_temps.into_iter().take(MAX_SMART_METRIC_DISKS) {
            samples.push(metrics::MetricSample {
                key: "plugin.serverbox.storage.disk_temp".into(),
                labels: vec![("dev".into(), dev)],
                value: metrics::MetricValue::Gauge(t),
                ts_ms: 0,
                unit: Some("°C".into()),
            });
        }
        samples.push(metrics::MetricSample {
            key: "plugin.serverbox.storage.smart_healthy".into(),
            labels: Vec::new(),
            value: metrics::MetricValue::Gauge(healthy as f64),
            ts_ms: 0,
            unit: None,
        });
        samples.push(metrics::MetricSample {
            key: "plugin.serverbox.storage.smart_warning".into(),
            labels: Vec::new(),
            value: metrics::MetricValue::Gauge(warning as f64),
            ts_ms: 0,
            unit: None,
        });
        samples.push(metrics::MetricSample {
            key: "plugin.serverbox.storage.smart_failed".into(),
            labels: Vec::new(),
            value: metrics::MetricValue::Gauge(failed as f64),
            ts_ms: 0,
            unit: None,
        });
        if let Some(mt) = max_temp {
            samples.push(metrics::MetricSample {
                key: "plugin.serverbox.storage.smart_max_temp".into(),
                labels: Vec::new(),
                value: metrics::MetricValue::Gauge(mt),
                ts_ms: 0,
                unit: Some("°C".into()),
            });
        }
        samples
    }

    fn load_darwin_smart_ui(lang: Lang) -> UiActionResult {
        let probe = match exec_shell(model::SMART_PROBE_DARWIN_COMMAND) {
            Ok(out) => model::parse_health_probe(&out.stdout),
            Err(_) => HealthProbe {
                disks: Vec::new(),
                locked: false,
            },
        };
        let smart_samples = build_smart_metric_samples(&probe);
        if !smart_samples.is_empty() {
            let _ = metrics::publish(&smart_samples);
        }
        if probe.disks.is_empty() {
            return patch_from(json!({
                "unsupportedText": L10n(lang).macos_no_smart_disks(),
                "smartLocked": false,
                "activityNotice": "",
                "disks": [],
                "volumes": [],
                "raidArrays": [],
                "zfsPools": [],
            }));
        }
        let disks: Vec<BlockDevice> = probe
            .disks
            .iter()
            .map(|h| {
                let name = h.device.rsplit('/').next().unwrap_or(&h.device).to_string();
                BlockDevice {
                    name,
                    path: h.device.clone(),
                    kind: "disk".into(),
                    size: 0,
                    model: None,
                    serial: None,
                    rotational: false,
                    transport: None,
                    removable: false,
                    read_only: true,
                    part_type: None,
                    part_type_unknown: false,
                    fstype: None,
                    label: None,
                    uuid: None,
                    mountpoints: Vec::new(),
                    mounted: false,
                    mountable: false,
                    expandable: false,
                    fs_size: None,
                    available: None,
                    used: None,
                    children: Vec::new(),
                }
            })
            .collect();
        let view = StorageView {
            disks,
            busy: HashMap::new(),
            system: Vec::new(),
            free: Vec::new(),
            overlaps: HashMap::new(),
            growable_partitions: Vec::new(),
            next_md: String::new(),
            raid_levels: Vec::new(),
            pool_layouts: Vec::new(),
            arrays: Vec::new(),
            pools: Vec::new(),
            tools: vec!["smartctl".into()],
        };
        build_view_patch(&view, &probe, None, lang)
    }

    fn load_full_ui(lang: Lang) -> Result<UiActionResult, Error> {
        let t = L10n(lang);
        match probe_live()? {
            ProbeOutcome::UnsupportedOs(os) if os.eq_ignore_ascii_case("darwin") => {
                Ok(load_darwin_smart_ui(lang))
            }
            ProbeOutcome::UnsupportedOs(os) => Ok(patch_from(json!({
                "unsupportedText": t.linux_only_unsupported(&os),
                "smartLocked": false,
                "activityNotice": "",
                "disks": [],
                "volumes": [],
                "raidArrays": [],
                "zfsPools": [],
            }))),
            ProbeOutcome::MissingLsblk => Ok(patch_from(json!({
                "unsupportedText": t.lsblk_missing_unsupported(),
                "smartLocked": false,
                "activityNotice": "",
                "disks": [],
                "volumes": [],
                "raidArrays": [],
                "zfsPools": [],
            }))),
            ProbeOutcome::Ready { view, user } => {
                let health = probe_health_non_root(&view);
                let mut res = build_view_patch(&view, &health, user.as_deref(), lang);
                res.patch
                    .insert("maintenanceTasks".into(), json!(load_maintenance_rows(lang)));
                Ok(res)
            }
        }
    }

    fn run_checked_action(
        action: &StorageAction,
        passphrase: Option<&str>,
        close_sheet: bool,
        lang: Lang,
    ) -> Result<UiActionResult, Error> {
        let t = L10n(lang);
        // Always re-probe fresh state right before executing any root mutation.
        let ProbeOutcome::Ready { view, .. } = probe_live()? else {
            let mut res = patch_from(json!({
                "secretPass": "",
                "secretPassConfirm": "",
                "confirmInput": "",
            }))
            .toast(UiTone::Danger, t.failed_read_storage_state());
            if close_sheet {
                res = res.close_sheet();
            }
            return Ok(res);
        };
        if let Err(err) = model::check(&view, action) {
            return Ok(patch_from(json!({
                "secretPass": "",
                "secretPassConfirm": "",
            }))
            .toast(UiTone::Danger, truncate_utf8(&err.localized(lang), 512)));
        }

        let (script, stdin_secret) = if action.needs_key() {
            let Some(pw) = passphrase else {
                return Ok(patch_from(json!({
                    "secretPass": "",
                    "secretPassConfirm": "",
                }))
                .toast(UiTone::Danger, model::StorageError::KeyRequired.localized(lang)));
            };
            if !model::passphrase_ok(pw) {
                return Ok(patch_from(json!({
                    "secretPass": "",
                    "secretPassConfirm": "",
                }))
                .toast(
                    UiTone::Danger,
                    model::StorageError::InvalidPassphrase.localized(lang),
                ));
            }
            match action.script_for_stdin() {
                Ok(s) => (s, Some(pw.as_bytes())),
                Err(e) => {
                    return Ok(patch_from(json!({
                        "secretPass": "",
                        "secretPassConfirm": "",
                    }))
                    .toast(UiTone::Danger, e.localized(lang)));
                }
            }
        } else {
            match action.script() {
                Ok(s) => (s, None),
                Err(e) => {
                    return Ok(patch_from(json!({
                        "secretPass": "",
                        "secretPassConfirm": "",
                    }))
                    .toast(UiTone::Danger, e.localized(lang)));
                }
            }
        };

        let exec_res = match stdin_secret {
            Some(bytes) => exec_root_shell_stdin(&script, bytes),
            None => exec_root_shell(&script),
        };
        let out = match exec_res {
            Ok(out) => out,
            // Preserve the current state across Monitor's `AppSudoDialog` retry;
            // the host clears secret fields when the retry finishes or is cancelled.
            Err(err) if is_monitor_sudo_error(&err) => return Err(err),
            Err(err) => {
                return Ok(patch_from(json!({
                    "secretPass": "",
                    "secretPassConfirm": "",
                }))
                .toast(
                    UiTone::Danger,
                    truncate_utf8(&t.action_failed(format!("{err:?}")), 512),
                ));
            }
        };

        if out.code != 0 {
            let msg = if !out.stderr.trim().is_empty() {
                out.stderr.trim().to_string()
            } else if !out.stdout.trim().is_empty() {
                out.stdout.trim().to_string()
            } else {
                t.command_exited_code(out.code)
            };
            // Multi-step mutations (e.g. `DeleteRaid` stopping the array before
            // a member superblock wipe fails) may have already changed device
            // state; reload the view while preserving the error toast even if
            // the refresh fails.
            let mut res = load_full_ui(lang).unwrap_or_else(|_| UiActionResult::new());
            res.patch.insert("secretPass".into(), json!(""));
            res.patch.insert("secretPassConfirm".into(), json!(""));
            return Ok(res.toast(UiTone::Danger, truncate_utf8(&msg, 512)));
        }

        let mut res = load_full_ui(lang)?;
        res.patch.insert("secretPass".into(), json!(""));
        res.patch.insert("secretPassConfirm".into(), json!(""));
        res.patch.insert("confirmInput".into(), json!(""));
        res.patch.insert("confirmActionJson".into(), json!(""));
        if close_sheet {
            res = res.close_sheet();
        }
        Ok(res.toast(
            UiTone::Success,
            truncate_utf8(&action_success_message(action, lang), 512),
        ))
    }

    impl api::Guest for StoragePlugin {
        fn get_view() -> Result<String, Error> {
            match probe_live()? {
                ProbeOutcome::Ready { view, .. } => {
                    serde_json::to_string(&view).map_err(|e| Error::Internal(e.to_string()))
                }
                ProbeOutcome::UnsupportedOs(os) => Err(Error::Unavailable(format!(
                    "storage requires Linux (detected: {os})"
                ))),
                ProbeOutcome::MissingLsblk => {
                    Err(Error::Unavailable("lsblk is unavailable".into()))
                }
            }
        }

        fn get_health() -> Result<String, Error> {
            let os_out = exec_shell("uname -s 2>/dev/null").ok();
            let is_darwin = os_out
                .as_ref()
                .is_some_and(|o| o.stdout.trim().eq_ignore_ascii_case("darwin"));
            if is_darwin {
                let out = exec_shell(model::SMART_PROBE_DARWIN_COMMAND)?;
                let probe = model::parse_health_probe(&out.stdout);
                let smart_samples = build_smart_metric_samples(&probe);
                if !smart_samples.is_empty() {
                    let _ = metrics::publish(&smart_samples);
                }
                return serde_json::to_string(&probe.disks)
                    .map_err(|e| Error::Internal(e.to_string()));
            }
            let out = exec_shell(model::HEALTH_COMMAND)?;
            let probe = model::parse_health_probe(&out.stdout);
            if probe.locked {
                let root_out = exec_root_shell(model::HEALTH_ROOT_COMMAND)?;
                let root_probe = HealthProbe {
                    disks: model::parse_health(&root_out.stdout),
                    locked: false,
                };
                let smart_samples = build_smart_metric_samples(&root_probe);
                if !smart_samples.is_empty() {
                    let _ = metrics::publish(&smart_samples);
                }
                return serde_json::to_string(&root_probe.disks)
                    .map_err(|e| Error::Internal(e.to_string()));
            }
            let smart_samples = build_smart_metric_samples(&probe);
            if !smart_samples.is_empty() {
                let _ = metrics::publish(&smart_samples);
            }
            serde_json::to_string(&probe.disks).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    impl ui::Guest for StoragePlugin {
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
                "load_health" => {
                    let root_out = match exec_root_shell(model::HEALTH_ROOT_COMMAND) {
                        Ok(o) => o,
                        Err(err) if is_monitor_sudo_error(&err) => return Err(err),
                        Err(err) => {
                            return UiActionResult::new()
                                .toast(
                                    UiTone::Warning,
                                    truncate_utf8(&t.smart_read_skipped(format!("{err:?}")), 512),
                                )
                                .to_json()
                                .map_err(|e| Error::Internal(e.to_string()));
                        }
                    };
                    let health = HealthProbe {
                        disks: model::parse_health(&root_out.stdout),
                        locked: false,
                    };
                    let smart_samples = build_smart_metric_samples(&health);
                    if !smart_samples.is_empty() {
                        let _ = metrics::publish(&smart_samples);
                    }
                    cache_smart_reading(&health.disks);
                    match probe_live()? {
                        ProbeOutcome::Ready { view, user } => {
                            let mut res = build_view_patch(&view, &health, user.as_deref(), lang);
                            res.patch.insert(
                                "maintenanceTasks".into(),
                                json!(load_maintenance_rows(lang)),
                            );
                            res.toast(UiTone::Success, t.smart_health_updated())
                        }
                        _ => load_full_ui(lang)?,
                    }
                }
                "open_schedule" => handle_open_schedule(&payload, lang),
                "save_schedule" => {
                    let task_id = str_field(&payload, "activeDevice");
                    if Maintenance::from_id(task_id).is_none() {
                        return UiActionResult::new()
                            .toast(UiTone::Warning, t.unknown_maintenance_task())
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    }
                    let every_raw = str_field(&payload, "formLayout");
                    let at_time = str_field(&payload, "formName").trim();
                    let cadence = match every_raw {
                        "weekly" => {
                            let Some((hour, minute)) = parse_hhmm(at_time) else {
                                return UiActionResult::new()
                                    .toast(UiTone::Warning, t.invalid_time_hhmm())
                                    .to_json()
                                    .map_err(|e| Error::Internal(e.to_string()));
                            };
                            let Some(weekday) = str_field(&payload, "formatLabel")
                                .trim()
                                .parse::<u8>()
                                .ok()
                                .filter(|&d| d <= 6)
                            else {
                                return UiActionResult::new()
                                    .toast(UiTone::Warning, t.invalid_day_of_week())
                                    .to_json()
                                    .map_err(|e| Error::Internal(e.to_string()));
                            };
                            Some(schedule::Cadence::Weekly(schedule::WeeklyCadence {
                                weekday,
                                hour,
                                minute,
                            }))
                        }
                        "monthly" => {
                            let Some((hour, minute)) = parse_hhmm(at_time) else {
                                return UiActionResult::new()
                                    .toast(UiTone::Warning, t.invalid_time_hhmm())
                                    .to_json()
                                    .map_err(|e| Error::Internal(e.to_string()));
                            };
                            let Some(day) = str_field(&payload, "mountPoint")
                                .trim()
                                .parse::<u8>()
                                .ok()
                                .filter(|&d| (1..=28).contains(&d))
                            else {
                                return UiActionResult::new()
                                    .toast(UiTone::Warning, t.invalid_day_of_month())
                                    .to_json()
                                    .map_err(|e| Error::Internal(e.to_string()));
                            };
                            Some(schedule::Cadence::Monthly(schedule::MonthlyCadence {
                                day,
                                hour,
                                minute,
                            }))
                        }
                        "off" => None,
                        _ => {
                            return UiActionResult::new()
                                .toast(UiTone::Warning, t.invalid_schedule_cadence())
                                .to_json()
                                .map_err(|e| Error::Internal(e.to_string()));
                        }
                    };
                    match schedule::set(task_id, cadence) {
                        Ok(rows) => patch_from(json!({
                            "maintenanceTasks": map_maintenance_rows(rows, lang),
                        }))
                        .close_sheet()
                        .toast(UiTone::Success, t.schedule_saved()),
                        Err(err) => {
                            let reason = error_code_string(&err);
                            UiActionResult::new().toast(
                                UiTone::Danger,
                                truncate_utf8(&t.schedule_failed(&reason), 512),
                            )
                        }
                    }
                }
                "run_maintenance" => {
                    let task_id = str_field(&payload, "taskId");
                    let outcome = schedule::run_now(task_id);
                    let rows = load_maintenance_rows(lang);
                    match outcome {
                        Ok(()) => patch_from(json!({
                            "maintenanceTasks": rows,
                        }))
                        .toast(UiTone::Success, t.maintenance_started()),
                        Err(err) => {
                            let reason = error_code_string(&err);
                            let msg = if reason == "sudoNeedsPassword" {
                                t.unattended_requires_nopasswd().to_string()
                            } else {
                                t.maintenance_failed(&reason)
                            };
                            patch_from(json!({
                                "maintenanceTasks": rows,
                            }))
                            .toast(UiTone::Warning, truncate_utf8(&msg, 512))
                        }
                    }
                }
                "open_disk" => handle_open_disk(&payload, lang),
                "open_volume" => handle_open_volume(&payload, lang),
                "open_mount" => handle_open_mount(&payload),
                "open_format" => handle_open_format(&payload),
                "open_unlock" => handle_open_unlock(&payload),
                "open_raid" => handle_open_raid(&payload, lang),
                "open_create_raid" => handle_open_create_raid(&payload, lang),
                "open_pool" => handle_open_pool(&payload, lang),
                "open_vdev" => handle_open_vdev(&payload, lang),
                "open_pool_form" => handle_open_pool_form(&payload, lang),
                "open_pick_device" => handle_open_pick_device(&payload, lang),
                "toggle_device" => handle_toggle_device(&payload, lang),
                "prepare_confirm" => handle_prepare_confirm(&payload, lang),
                "smart_test" => {
                    let device = {
                        let d = str_field(&payload, "device");
                        if !d.is_empty() {
                            d.to_string()
                        } else {
                            str_field(&payload, "activeDevice").to_string()
                        }
                    };
                    let long = bool_field(&payload, "long");
                    let from_sheet = bool_field(&payload, "fromSheet");
                    run_checked_action(
                        &StorageAction::SmartTest { device, long },
                        None,
                        from_sheet,
                        lang,
                    )?
                }
                "scrub_pool" => {
                    let name = {
                        let n = str_field(&payload, "name");
                        if !n.is_empty() {
                            n.to_string()
                        } else {
                            str_field(&payload, "activePool").to_string()
                        }
                    };
                    let from_sheet = bool_field(&payload, "fromSheet");
                    run_checked_action(&StorageAction::ScrubPool { name }, None, from_sheet, lang)?
                }
                "exec_direct" => {
                    let op = str_field(&payload, "op");
                    let (action, pw): (StorageAction, Option<&str>) = match op {
                        "mount" => (
                            StorageAction::Mount {
                                device: str_field(&payload, "activeDevice").to_string(),
                                mountpoint: str_field(&payload, "mountPoint").trim().to_string(),
                                persist: bool_field(&payload, "mountPersist"),
                                own: bool_field(&payload, "mountOwn"),
                            },
                            None,
                        ),
                        "unmount" => (
                            StorageAction::Unmount {
                                mountpoint: str_field(&payload, "mountPoint").trim().to_string(),
                            },
                            None,
                        ),
                        "unlock" => (
                            StorageAction::Unlock {
                                device: str_field(&payload, "activeDevice").to_string(),
                            },
                            Some(str_field(&payload, "secretPass")),
                        ),
                        "lock" => (
                            StorageAction::Lock {
                                device: str_field(&payload, "activeDevice").to_string(),
                            },
                            None,
                        ),
                        "grow_partition" => (
                            StorageAction::GrowPartition {
                                device: str_field(&payload, "activeDevice").to_string(),
                            },
                            None,
                        ),
                        "expand_fs" => (
                            StorageAction::ExpandFilesystem {
                                device: str_field(&payload, "activeDevice").to_string(),
                            },
                            None,
                        ),
                        "online_in_pool" => (
                            StorageAction::OnlineInPool {
                                name: str_field(&payload, "activePool").to_string(),
                                device: str_field(&payload, "activeVdev").to_string(),
                            },
                            None,
                        ),
                        "remove_from_pool" => (
                            StorageAction::RemoveFromPool {
                                name: str_field(&payload, "activePool").to_string(),
                                device: str_field(&payload, "activeVdev").to_string(),
                            },
                            None,
                        ),
                        _ => {
                            return UiActionResult::new()
                                .toast(UiTone::Danger, t.unknown_storage_operation())
                                .to_json()
                                .map_err(|e| Error::Internal(e.to_string()));
                        }
                    };
                    run_checked_action(&action, pw, true, lang)?
                }
                "execute_confirmed" => {
                    let Ok(action) = serde_json::from_str::<StorageAction>(str_field(
                        &payload,
                        "confirmActionJson",
                    )) else {
                        return patch_from(json!({
                            "secretPass": "",
                            "secretPassConfirm": "",
                            "confirmInput": "",
                        }))
                        .close_sheet()
                        .toast(UiTone::Danger, t.invalid_pending_action())
                        .to_json()
                        .map_err(|e| Error::Internal(e.to_string()));
                    };
                    let Some(expected) = expected_confirm_for_action(&action) else {
                        return patch_from(json!({
                            "secretPass": "",
                            "secretPassConfirm": "",
                            "confirmInput": "",
                        }))
                        .close_sheet()
                        .toast(UiTone::Danger, t.action_no_confirmation())
                        .to_json()
                        .map_err(|e| Error::Internal(e.to_string()));
                    };
                    let typed = str_field(&payload, "confirmInput").trim();
                    if expected.is_empty() || typed != expected {
                        return UiActionResult::new()
                            .toast(UiTone::Warning, t.type_expected_to_confirm(&expected))
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    }
                    let pw = action
                        .needs_key()
                        .then(|| str_field(&payload, "secretPass"));
                    let mut res = run_checked_action(&action, pw, true, lang)?;
                    res.patch.insert("secretPass".into(), json!(""));
                    res.patch.insert("secretPassConfirm".into(), json!(""));
                    res.patch.insert("confirmInput".into(), json!(""));
                    res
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
            // Strictly non-root probe only.
            let node = match probe_live()? {
                ProbeOutcome::Ready { view, .. } => {
                    let phys: Vec<&BlockDevice> =
                        view.disks.iter().filter(|d| is_physical_disk(d)).collect();
                    let total: u64 = phys.iter().map(|d| d.size).sum();
                    let mounted = view
                        .disks
                        .iter()
                        .flat_map(BlockDevice::walk)
                        .filter(|d| d.mounted)
                        .count();
                    let degraded = view.arrays.iter().filter(|a| a.degraded()).count()
                        + view
                            .pools
                            .iter()
                            .filter(|p| !p.health.eq_ignore_ascii_case("ONLINE"))
                            .count();
                    let smart_badge = cached_smart_summary_badge(lang);
                    let mut badge_row = vec![
                        UiNode::badge(t.card_disks_cap(phys.len(), format_bytes(total)))
                            .icon("storage")
                            .tone(if degraded > 0 {
                                UiTone::Danger
                            } else {
                                UiTone::Success
                            })
                            .build(),
                        UiNode::text(t.card_mounted_free(mounted, view.free.len()))
                            .style("caption")
                            .build(),
                    ];
                    if let Some(sb) = smart_badge {
                        badge_row.push(sb);
                    }
                    let mut children = vec![UiNode::row(8.0, badge_row)];
                    if degraded > 0 {
                        children.push(
                            UiNode::banner(t.banner_degraded())
                                .icon("warning")
                                .title(t.card_degraded_volumes(degraded))
                                .tone(UiTone::Danger)
                                .build(),
                        );
                    }
                    UiNode::column(8.0, children)
                }
                ProbeOutcome::UnsupportedOs(_) => match cached_smart_summary_badge(lang) {
                    Some(sb) => UiNode::row(8.0, vec![sb]),
                    None => UiNode::hidden(),
                },
                ProbeOutcome::MissingLsblk => match cached_smart_summary_badge(lang) {
                    Some(sb) => UiNode::row(8.0, vec![sb]),
                    None => UiNode::text(t.lsblk_unavailable()).style("caption").build(),
                },
            };
            serde_json::to_string(&node).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    fn cached_smart_summary_badge(lang: Lang) -> Option<UiNode> {
        let t = L10n(lang);
        let samples = metrics::query_latest("plugin.serverbox.storage.smart_").ok()?;
        let mut healthy = 0u64;
        let mut warning = 0u64;
        let mut failed = 0u64;
        let mut count_ts_ms: Option<u64> = None;
        let mut max_temp: Option<(f64, u64)> = None;
        for s in samples {
            let val = match s.value {
                metrics::MetricValue::Gauge(v) => v,
                metrics::MetricValue::Counter(v) => v as f64,
                _ => continue,
            };
            match s.key.as_str() {
                "plugin.serverbox.storage.smart_healthy" => {
                    healthy = val.max(0.0).round() as u64;
                    count_ts_ms = Some(count_ts_ms.map_or(s.ts_ms, |m| m.max(s.ts_ms)));
                }
                "plugin.serverbox.storage.smart_warning" => {
                    warning = val.max(0.0).round() as u64;
                    count_ts_ms = Some(count_ts_ms.map_or(s.ts_ms, |m| m.max(s.ts_ms)));
                }
                "plugin.serverbox.storage.smart_failed" => {
                    failed = val.max(0.0).round() as u64;
                    count_ts_ms = Some(count_ts_ms.map_or(s.ts_ms, |m| m.max(s.ts_ms)));
                }
                "plugin.serverbox.storage.smart_max_temp" if val.is_finite() => {
                    max_temp = Some((val, s.ts_ms));
                }
                _ => {}
            }
        }
        let batch_ts = count_ts_ms?;
        if healthy + warning + failed == 0 {
            return None;
        }
        let fresh_temp = max_temp
            .filter(|(_, ts)| *ts >= batch_ts)
            .map(|(t, _)| t);
        let temp_suffix = fresh_temp
            .map(|t| format!(" · {:.0}°C", t))
            .unwrap_or_default();
        let (label, tone) = if failed > 0 {
            (format!("{}{temp_suffix}", t.card_smart_fail(failed)), UiTone::Danger)
        } else if warning > 0 {
            (format!("{}{temp_suffix}", t.card_smart_wear(warning)), UiTone::Warning)
        } else {
            (format!("{}{temp_suffix}", t.card_smart_pass(healthy)), UiTone::Success)
        };
        Some(
            UiNode::badge(label)
                .icon("health_and_safety")
                .tone(tone)
                .build(),
        )
    }

    impl probes::Guest for StoragePlugin {
        fn spec() -> Result<Vec<probes::ProbeDef>, Error> {
            Ok(vec![
                probes::ProbeDef {
                    id: "diskstats".into(),
                    os: vec![Os::Linux],
                    source: probes::ProbeSource::ReadFiles(vec!["/proc/diskstats".into()]),
                    tier: probes::ProbeTier::Medium,
                    priority: 140,
                    dedup_key: Some("linux:proc-diskstats".into()),
                    requires_root: false,
                    timeout_ms: 2000,
                },
                probes::ProbeDef {
                    id: "mdstat".into(),
                    os: vec![Os::Linux],
                    source: probes::ProbeSource::ReadFiles(vec!["/proc/mdstat".into()]),
                    tier: probes::ProbeTier::Slow,
                    priority: 120,
                    dedup_key: Some("linux:proc-mdstat".into()),
                    requires_root: false,
                    timeout_ms: 2000,
                },
                probes::ProbeDef {
                    id: "smart-linux".into(),
                    os: vec![Os::Linux],
                    source: probes::ProbeSource::ExecCmd(model::SMART_PROBE_LINUX_COMMAND.into()),
                    tier: probes::ProbeTier::Slow,
                    priority: 80,
                    dedup_key: Some("linux:smartctl-standby".into()),
                    requires_root: false,
                    timeout_ms: 8000,
                },
                probes::ProbeDef {
                    id: "smart-darwin".into(),
                    os: vec![Os::Darwin],
                    source: probes::ProbeSource::ExecCmd(model::SMART_PROBE_DARWIN_COMMAND.into()),
                    tier: probes::ProbeTier::Slow,
                    priority: 80,
                    dedup_key: Some("darwin:smartctl-standby".into()),
                    requires_root: false,
                    timeout_ms: 8000,
                },
            ])
        }

        fn parse(results: Vec<probes::ProbeResult>) -> Result<(), Error> {
            let mut samples = Vec::new();
            for item in results {
                match (item.probe_id.as_str(), item.payload) {
                    ("diskstats", probes::ProbePayload::Files(blobs)) => {
                        for blob in blobs {
                            if blob.path == "/proc/diskstats"
                                && let Some(bytes) = blob.content
                                && let Ok(text) = std::str::from_utf8(&bytes)
                            {
                                let (devices, inflight) = parse_proc_diskstats_summary(text);
                                samples.push(metrics::MetricSample {
                                    key: "plugin.serverbox.storage.block_devices".into(),
                                    labels: Vec::new(),
                                    value: metrics::MetricValue::Gauge(devices as f64),
                                    ts_ms: 0,
                                    unit: None,
                                });
                                samples.push(metrics::MetricSample {
                                    key: "plugin.serverbox.storage.inflight_io".into(),
                                    labels: Vec::new(),
                                    value: metrics::MetricValue::Gauge(inflight as f64),
                                    ts_ms: 0,
                                    unit: None,
                                });
                            }
                        }
                    }
                    ("mdstat", probes::ProbePayload::Files(blobs)) => {
                        for blob in blobs {
                            if blob.path == "/proc/mdstat"
                                && let Some(bytes) = blob.content
                                && let Ok(text) = std::str::from_utf8(&bytes)
                            {
                                let arrays = model::parse_mdstat(text);
                                let degraded = arrays
                                    .iter()
                                    .filter(|a| {
                                        a.members.iter().any(|m| m.faulty)
                                            || matches!(
                                                (a.raid_disks, a.working_disks),
                                                (Some(n), Some(w)) if w < n
                                            )
                                    })
                                    .count();
                                samples.push(metrics::MetricSample {
                                    key: "plugin.serverbox.storage.raid_arrays".into(),
                                    labels: Vec::new(),
                                    value: metrics::MetricValue::Gauge(arrays.len() as f64),
                                    ts_ms: 0,
                                    unit: None,
                                });
                                samples.push(metrics::MetricSample {
                                    key: "plugin.serverbox.storage.raid_degraded".into(),
                                    labels: Vec::new(),
                                    value: metrics::MetricValue::Gauge(degraded as f64),
                                    ts_ms: 0,
                                    unit: None,
                                });
                            }
                        }
                    }
                    ("smart-linux" | "smart-darwin", probes::ProbePayload::CmdOutput(out)) => {
                        let stdout = String::from_utf8_lossy(&out.stdout);
                        let probe = model::parse_health_probe(&stdout);
                        samples.extend(build_smart_metric_samples(&probe));
                    }
                    _ => {}
                }
            }
            if !samples.is_empty() {
                metrics::publish(&samples)?;
            }
            Ok(())
        }
    }

    impl background::Guest for StoragePlugin {
        fn spec() -> Result<background::BackgroundSpec, Error> {
            Ok(background::BackgroundSpec {
                watches: vec![
                    background::WatchDef {
                        id: "arrays-pools".into(),
                        os: vec![Os::Linux],
                        interval_secs: 300,
                        timeout_secs: 30,
                    },
                    background::WatchDef {
                        id: "smart".into(),
                        os: vec![Os::Linux],
                        interval_secs: 3600,
                        timeout_secs: 60,
                    },
                ],
                tasks: vec![
                    background::TaskDef {
                        id: Maintenance::Scrub.id().into(),
                        os: vec![Os::Linux],
                        label: Maintenance::Scrub.label().into(),
                        timeout_secs: 300,
                    },
                    background::TaskDef {
                        id: Maintenance::SmartShort.id().into(),
                        os: vec![Os::Linux],
                        label: Maintenance::SmartShort.label().into(),
                        timeout_secs: 120,
                    },
                    background::TaskDef {
                        id: Maintenance::SmartLong.id().into(),
                        os: vec![Os::Linux],
                        label: Maintenance::SmartLong.label().into(),
                        timeout_secs: 120,
                    },
                ],
            })
        }

        fn run_watch(watch_id: String) -> Result<(), Error> {
            match watch_id.as_str() {
                "arrays-pools" => {
                    let cmd = format!(
                        "PATH=\"$PATH:/usr/sbin:/sbin\"\n\
                         echo '### mdstat'; cat /proc/mdstat 2>/dev/null\n\
                         echo '### zpool'; {} 2>/dev/null\n\
                         true",
                        model::ZPOOL_LIST_COMMAND
                    );
                    let out = exec_shell(&cmd)?;
                    let mut mdstat = String::new();
                    let mut zpool = String::new();
                    let mut current = "";
                    for line in out.stdout.lines() {
                        if let Some(sec) = line.strip_prefix("### ") {
                            current = sec.trim();
                            continue;
                        }
                        match current {
                            "mdstat" => {
                                mdstat.push_str(line);
                                mdstat.push('\n');
                            }
                            "zpool" => {
                                zpool.push_str(line);
                                zpool.push('\n');
                            }
                            _ => {}
                        }
                    }
                    let arrays = model::parse_mdstat(&mdstat);
                    let pools = model::parse_zpool_list(&zpool);
                    let mut state = load_arrays_pools_state();
                    let notices = evaluate_arrays_pools(&mut state, &arrays, &pools);
                    merge_pending_notices(&mut state.pending_notices, notices);
                    flush_pending_notices(&mut state.pending_notices);
                    save_arrays_pools_state(&state);
                    Ok(())
                }
                "smart" => {
                    // Snapshot the current sequence watermark BEFORE running
                    // the live SMART probe so any interactive reading cached
                    // prior to this live success cannot replay later, while a
                    // reading cached AFTER this live probe starts stays eligible.
                    let seq_before_live = read_smart_seq_counter();
                    let live_disks = match exec_root_shell(model::HEALTH_ROOT_COMMAND) {
                        Ok(out) if out.code == 0 => {
                            let parsed = model::parse_health(&out.stdout);
                            let probe = HealthProbe {
                                disks: parsed.clone(),
                                locked: false,
                            };
                            let samples = build_smart_metric_samples(&probe);
                            if !samples.is_empty() {
                                let _ = metrics::publish(&samples);
                            }
                            Some(parsed)
                        }
                        _ => None,
                    };
                    let mut state = load_smart_state();
                    let disks = if let Some(live) = live_disks {
                        state.last_reading_seq = state.last_reading_seq.max(seq_before_live);
                        Some(live)
                    } else {
                        kv::bucket(WATCH_BUCKET)
                            .get_json::<CachedSmartReading>(SMART_READING_KEY)
                            .ok()
                            .flatten()
                            .and_then(|reading| {
                                if reading.seq > state.last_reading_seq {
                                    state.last_reading_seq = reading.seq;
                                    Some(reading.disks)
                                } else {
                                    None
                                }
                            })
                    };
                    let has_disks = disks.is_some();
                    if let Some(disks) = disks {
                        let notices = evaluate_disks(&mut state, &disks);
                        merge_pending_notices(&mut state.pending_notices, notices);
                    }
                    if !state.pending_notices.is_empty() || has_disks {
                        flush_pending_notices(&mut state.pending_notices);
                        save_smart_state(&state);
                    }
                    Ok(())
                }
                other => Err(Error::NotFound(format!("unknownWatch:{other}"))),
            }
        }

        fn run_task(task_id: String) -> Result<(), Error> {
            let Some(task) = Maintenance::from_id(&task_id) else {
                return Err(Error::InvalidArgument("invalidTask".into()));
            };
            let run_result: Result<(), (Error, String)> = (|| {
                let disks: Vec<String> = match task {
                    Maintenance::Scrub => Vec::new(),
                    Maintenance::SmartShort | Maintenance::SmartLong => {
                        let out = exec_root_shell(model::HEALTH_ROOT_COMMAND).map_err(|e| {
                            let code = error_code_string(&e);
                            (e, code)
                        })?;
                        if out.code != 0 {
                            let reason = stderr_failure_reason(&out.stderr);
                            let err = if reason == "sudoNeedsPassword" {
                                Error::PermissionDenied(reason.clone())
                            } else {
                                Error::Internal(reason.clone())
                            };
                            return Err((err, reason));
                        }
                        let health = model::parse_health(&out.stdout);
                        health
                            .iter()
                            .filter(|d| d.supported && d.testing.is_none())
                            .map(|d| d.device.clone())
                            .collect()
                    }
                };
                if task != Maintenance::Scrub && disks.is_empty() {
                    return Ok(());
                }
                let script = task.script(&disks).map_err(|e| {
                    let msg = e.message().to_string();
                    (Error::InvalidArgument(msg.clone()), msg)
                })?;
                let out = exec_root_shell(&script).map_err(|e| {
                    let code = error_code_string(&e);
                    (e, code)
                })?;
                if out.code == 0 {
                    return Ok(());
                }
                let reason = stderr_failure_reason(&out.stderr);
                let err = if reason == "sudoNeedsPassword" {
                    Error::PermissionDenied(reason.clone())
                } else {
                    Error::Internal(reason.clone())
                };
                Err((err, reason))
            })();

            if let Err((err, reason)) = run_result {
                let body = if reason == "sudoNeedsPassword" {
                    "Unattended execution requires running Monitor as root or a NOPASSWD sudoers rule.".to_string()
                } else {
                    reason.clone()
                };
                let _ = notify::send(&notify::Notice {
                    key: format!("maintenance:{task_id}"),
                    level: notify::Severity::Warning,
                    subject: format!("Storage maintenance did not run: {}", task.label()),
                    body,
                    kind: Some("storage.maintenanceFailed".into()),
                    params_json: Some(
                        json!({ "task": task_id, "error": reason }).to_string(),
                    ),
                    push: true,
                });
                return Err(err);
            }
            Ok(())
        }
    }

    export!(StoragePlugin);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_proc_diskstats_whole_disks() {
        let raw = "\
   8       0 sda 100 0 200 10 50 0 100 5 2 15 15
   8       1 sda1 100 0 200 10 50 0 100 5 2 15 15
 259       0 nvme0n1 300 0 600 20 80 0 160 8 4 28 28
 259       1 nvme0n1p1 300 0 600 20 80 0 160 8 4 28 28
 259       2 nvme0n10 300 0 600 20 80 0 160 8 1 28 28
   9       1 md1 10 0 20 1 5 0 10 1 2 5 5
   9      10 md10 10 0 20 1 5 0 10 1 3 5 5
   9      11 md10p1 10 0 20 1 5 0 10 1 9 5 5
   7       0 loop0 0 0 0 0 0 0 0 0 0 0 0
";
        assert_eq!(parse_proc_diskstats_summary(raw), (5, 12));
    }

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
        assert!(
            spec.sheets.len() <= 16,
            "too many sheets: {}",
            spec.sheets.len()
        );
        let encoded = spec.to_json().expect("serialize spec");
        let roundtrip: UiSpec = serde_json::from_str(&encoded).expect("deserialize spec");
        assert_eq!(roundtrip, spec);
    }

    #[test]
    fn view_patch_and_device_overlap_picker_work() {
        let raw = r###"### os
Linux
### user
lk
### lsblk
{"blockdevices":[
  {"name":"sda","path":"/dev/sda","type":"disk","size":500107862016,"model":"Samsung SSD","rota":false,"tran":"sata","rm":false,"ro":false,"mountpoints":[null],
   "children":[{"name":"sda1","path":"/dev/sda1","type":"part","size":499570991104,"fstype":"ext4","mountpoints":["/"],"fsavail":"400000000000","fsused":"60000000000"}]},
  {"name":"sdb","path":"/dev/sdb","type":"disk","size":10737418240,"model":"Test Disk","rota":true,"tran":"sata","rm":false,"ro":false,"mountpoints":[null],
   "children":[{"name":"sdb1","path":"/dev/sdb1","type":"part","size":5368709120,"mountpoints":[null]}]}
]}
### mdstat
### zpool
### zstatus
### tools
mdadm
zpool
smartctl
mkfs.ext4
sfdisk
wipefs
cryptsetup
"###;
        let ProbeOutcome::Ready { view, user } = model::parse_probe(raw) else {
            panic!("expected ready probe");
        };
        let health = HealthProbe {
            disks: Vec::new(),
            locked: true,
        };
        let patch = build_view_patch(&view, &health, user.as_deref(), Lang::En);
        assert_eq!(patch.patch["diskCountText"], json!("2"));
        assert_eq!(patch.patch["mountedCountText"], json!("1"));
        assert_eq!(patch.patch["smartLocked"], json!(true));
        assert_eq!(patch.patch["hasCryptsetup"], json!(true));

        // Selecting /dev/sdb then trying to select its child /dev/sdb1 must be refused.
        let view_json = serde_json::to_string(&view).unwrap();
        let r1 = handle_toggle_device(&json!({
            "path": "/dev/sdb",
            "__value": true,
            "selectedDevices": [],
            "viewJson": view_json,
        }), Lang::En);
        assert_eq!(r1.patch["selectedDevices"], json!(["/dev/sdb"]));

        let r2 = handle_toggle_device(&json!({
            "path": "/dev/sdb1",
            "__value": true,
            "selectedDevices": ["/dev/sdb"],
            "viewJson": view_json,
        }), Lang::En);
        assert!(!r2.patch.contains_key("selectedDevices"));
        assert!(!r2.effects.is_empty());
    }

    #[test]
    fn l10n_covers_all_locales_and_preserves_ui_templates() {
        for lang in Lang::ALL {
            let encoded = build_spec(lang).to_json().expect("spec json");
            // UI state interpolation tokens must remain intact in every locale.
            assert!(encoded.contains("{{detailTitle}}"), "missing detailTitle in {lang:?}");
            assert!(encoded.contains("{{activeDevice}}"), "missing activeDevice in {lang:?}");
            assert!(encoded.contains("{{activePool}}"), "missing activePool in {lang:?}");
            assert!(encoded.contains("{{activeVdev}}"), "missing activeVdev in {lang:?}");
        }

        let zh = build_spec(Lang::Zh).to_json().expect("zh spec");
        assert!(zh.contains("物理磁盘"));
        assert!(zh.contains("磁盘 · {{detailTitle}}"));
        assert!(zh.contains("格式化 {{activeDevice}}"));

        let zh_tw = build_spec(Lang::ZhTw).to_json().expect("zh-tw spec");
        assert!(zh_tw.contains("實體磁碟"));
        assert!(zh_tw.contains("磁碟 · {{detailTitle}}"));

        let de = build_spec(Lang::De).to_json().expect("de spec");
        assert!(de.contains("Physische Festplatten"));
        assert!(de.contains("Festplatte · {{detailTitle}}"));

        let ja = build_spec(Lang::Ja).to_json().expect("ja spec");
        assert!(ja.contains("物理ディスク"));

        let msg_ja = action_success_message(
            &StorageAction::Format {
                device: "/dev/sdb".into(),
                fstype: "ext4".into(),
                label: None,
                encrypt: false,
            },
            Lang::Ja,
        );
        assert!(msg_ja.contains("/dev/sdb") && msg_ja.contains("ext4"));

        let msg_zhtw = action_success_message(
            &StorageAction::RemoveFromRaid {
                array: "md0".into(),
                device: "/dev/sdb".into(),
            },
            Lang::ZhTw,
        );
        assert_eq!(msg_zhtw, "已從 /dev/md0 移除 /dev/sdb");

        let rows_de = build_maintenance_rows(
            &[("scrub".into(), "weekly".into(), "03:00".into(), 6, None, None)],
            Lang::De,
        );
        assert_eq!(rows_de[0]["title"], "ZFS-Bereinigung & RAID-Prüfung");
        assert_eq!(rows_de[0]["subtitle"], "Wöchentlich · So 03:00");
        assert_eq!(rows_de[0]["meta"], "Nie ausgeführt");

        assert_eq!(
            busy_reason_label("raidMember", Lang::Zh),
            "RAID 成员"
        );
        assert_eq!(
            model::StorageError::InvalidPassphrase.localized(Lang::Fr),
            "La phrase secrète doit faire 8–512 octets sur une seule ligne"
        );
        let ref_ru = model::Refusal {
            status: 409,
            error: model::RefusalCode::InUse,
            device: Some("/dev/sda".into()),
            why: Some("raidMember".into()),
        }
        .localized(Lang::Ru);
        assert_eq!(ref_ru, "/dev/sda используется (Участник RAID)");
    }
}
