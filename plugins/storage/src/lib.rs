//! Standalone `serverbox.storage` plugin for ServerBox App & Monitor.
//!
//! Zero host crate dependencies (`sbm_parser` is NOT imported) and zero `regex`
//! dependency: Linux block device probing (`lsblk`), `/proc/mdstat`, ZFS pools
//! (`zpool`), SMART health (`smartctl`), safety validation, root script
//! generation, and reactive UI live entirely inside this `wasm32-wasip2` plugin.

pub mod model;

use std::collections::{HashMap, HashSet};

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
    UiActionResult, UiActionSpec, UiConfirmSpec, UiDataColumn, UiDerived, UiDerivedOp, UiEffect,
    UiHeaderAction, UiItemMenuAction, UiNode, UiOption, UiSheetSpec, UiSpec, UiTone,
    i18n::{Lang, pick_zh_tw},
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
    let disks_tab = UiNode::column(
        10.0,
        vec![
            UiNode::SearchBar {
                id: "storage_search".into(),
                bind: "query".into(),
                placeholder: Some(pick_zh_tw(lang, "Filter disks and volumes by name, model, mount, fstype...", "按名称、型号、挂载点或文件系统筛选磁盘和卷...", "依名稱、型號、掛載點或檔案系統篩選磁碟與卷...").into()),
            },
            UiNode::ChipGroup {
                id: "volume_filter".into(),
                selected: vec!["all".into()],
                bind: Some("volumeFilter".into()),
                multi: false,
                options: vec![
                    UiOption::new("all", pick_zh_tw(lang, "All", "全部", "全部")),
                    UiOption::new("mounted", pick_zh_tw(lang, "Mounted", "已挂载", "已掛載")),
                    UiOption::new("free", pick_zh_tw(lang, "Free", "空闲", "空閒")),
                    UiOption::new("luks", "LUKS"),
                    UiOption::new("growable", pick_zh_tw(lang, "Growable", "可扩展", "可擴展")),
                ],
                action: None,
            },
            UiNode::SectionHeader {
                label: pick_zh_tw(lang, "Physical Disks", "物理磁盘", "實體磁碟").into(),
                count_key: Some("filteredDiskCount".into()),
            },
            UiNode::ItemList {
                id: "disks_list".into(),
                items_key: "filteredDisks".into(),
                item_key: "path".into(),
                title_field: "title".into(),
                subtitle_field: Some("subtitle".into()),
                subtitle_prefix: None,
                subtitle_monospace: true,
                badge_field: Some("healthBadge".into()),
                tag_field: Some("tag".into()),
                meta_field: Some("meta".into()),
                enabled_field: None,
                toggle_action: None,
                row_action: Some(
                    UiActionSpec::remote("open_disk")
                        .with_from_row("path", "path")
                        .with_send_keys(["viewJson", "healthJson"]),
                ),
                menu_actions: vec![
                    UiItemMenuAction {
                        label: pick_zh_tw(lang, "Inspect & SMART", "详情与 SMART", "詳情與 SMART").into(),
                        icon: Some("visibility".into()),
                        destructive: false,
                        action: UiActionSpec::remote("open_disk")
                            .with_from_row("path", "path")
                            .with_send_keys(["viewJson", "healthJson"]),
                    },
                    UiItemMenuAction {
                        label: pick_zh_tw(lang, "Short SMART test", "SMART 快速测试", "SMART 快速測試").into(),
                        icon: Some("play_arrow".into()),
                        destructive: false,
                        action: UiActionSpec::remote("smart_test")
                            .with_arg("long", false)
                            .with_from_row("device", "path"),
                    },
                ],
                empty_text: Some(pick_zh_tw(lang, "No physical disks found", "未找到物理磁盘", "找不到實體磁碟").into()),
                empty_icon: Some("storage".into()),
            },
            UiNode::SectionHeader {
                label: pick_zh_tw(lang, "Volumes & Partitions", "卷与分区", "卷與分割區").into(),
                count_key: Some("filteredVolumeCount".into()),
            },
            UiNode::ItemList {
                id: "volumes_list".into(),
                items_key: "filteredVolumes".into(),
                item_key: "path".into(),
                title_field: "title".into(),
                subtitle_field: Some("subtitle".into()),
                subtitle_prefix: None,
                subtitle_monospace: true,
                badge_field: Some("badge".into()),
                tag_field: Some("tag".into()),
                meta_field: Some("meta".into()),
                enabled_field: None,
                toggle_action: None,
                row_action: Some(
                    UiActionSpec::remote("open_volume")
                        .with_from_row("path", "path")
                        .with_send_keys(["viewJson"]),
                ),
                menu_actions: vec![UiItemMenuAction {
                    label: pick_zh_tw(lang, "Manage", "管理", "管理").into(),
                    icon: Some("tune".into()),
                    destructive: false,
                    action: UiActionSpec::remote("open_volume")
                        .with_from_row("path", "path")
                        .with_send_keys(["viewJson"]),
                }],
                empty_text: Some(pick_zh_tw(lang, "No matching volumes", "无匹配卷", "無符合的卷").into()),
                empty_icon: Some("storage".into()),
            },
        ],
    );

    let raid_tab = UiNode::column(
        10.0,
        vec![
            UiNode::Cond {
                key: "hasMdadm".into(),
                equals: Some(json!("missing")),
                truthy: None,
                then: vec![UiNode::Empty {
                    title: pick_zh_tw(lang, "mdadm not installed", "未安装 mdadm", "未安裝 mdadm").into(),
                    subtitle: Some(pick_zh_tw(lang, "mdadm is not installed on this host.", "此主机未安装 mdadm。", "此主機未安裝 mdadm。").into()),
                    subtitle_key: None,
                    icon: Some("layers".into()),
                    action_label: None,
                    action: None,
                }],
                otherwise: vec![
                    UiNode::Cond {
                        key: "hasMdadm".into(),
                        equals: Some(json!("ready")),
                        truthy: None,
                        then: vec![UiNode::row(
                            8.0,
                            vec![UiNode::Button {
                                id: "create_raid_btn".into(),
                                label: pick_zh_tw(lang, "Create RAID array", "创建 RAID 阵列", "建立 RAID 陣列").into(),
                                icon: Some("add".into()),
                                primary: true,
                                destructive: false,
                                disabled: false,
                                disabled_key: Some("cannotCreateRaid".into()),
                                action: Some(
                                    UiActionSpec::remote("open_create_raid")
                                        .with_send_keys(["viewJson"]),
                                ),
                            }],
                        )],
                        otherwise: vec![],
                    },
                    UiNode::SectionHeader {
                        label: pick_zh_tw(lang, "Software RAID Arrays", "软件 RAID 阵列", "軟體 RAID 陣列").into(),
                        count_key: Some("raidCount".into()),
                    },
                    UiNode::ItemList {
                        id: "raid_list".into(),
                        items_key: "raidArrays".into(),
                        item_key: "name".into(),
                        title_field: "title".into(),
                        subtitle_field: Some("subtitle".into()),
                        subtitle_prefix: None,
                        subtitle_monospace: true,
                        badge_field: Some("badge".into()),
                        tag_field: Some("level".into()),
                        meta_field: Some("meta".into()),
                        enabled_field: None,
                        toggle_action: None,
                        row_action: Some(
                            UiActionSpec::remote("open_raid")
                                .with_from_row("name", "name")
                                .with_send_keys(["viewJson"]),
                        ),
                        menu_actions: vec![UiItemMenuAction {
                            label: pick_zh_tw(lang, "Manage", "管理", "管理").into(),
                            icon: Some("tune".into()),
                            destructive: false,
                            action: UiActionSpec::remote("open_raid")
                                .with_from_row("name", "name")
                                .with_send_keys(["viewJson"]),
                        }],
                        empty_text: Some(pick_zh_tw(lang, "No software RAID arrays", "暂无软件 RAID 阵列", "尚無軟體 RAID 陣列").into()),
                        empty_icon: Some("layers".into()),
                    },
                ],
            },
        ],
    );

    let zfs_tab = UiNode::column(
        10.0,
        vec![
            UiNode::Cond {
                key: "hasZpool".into(),
                equals: Some(json!("missing")),
                truthy: None,
                then: vec![UiNode::Empty {
                    title: pick_zh_tw(lang, "zpool not installed", "未安装 zpool", "未安裝 zpool").into(),
                    subtitle: Some(pick_zh_tw(lang, "zpool is not installed on this host.", "此主机未安装 zpool。", "此主機未安裝 zpool。").into()),
                    subtitle_key: None,
                    icon: Some("layers".into()),
                    action_label: None,
                    action: None,
                }],
                otherwise: vec![
                    UiNode::Cond {
                        key: "hasZpool".into(),
                        equals: Some(json!("ready")),
                        truthy: None,
                        then: vec![UiNode::row(
                            8.0,
                            vec![UiNode::Button {
                                id: "create_pool_btn".into(),
                                label: pick_zh_tw(lang, "Create ZFS pool", "创建 ZFS 存储池", "建立 ZFS 儲存池").into(),
                                icon: Some("add".into()),
                                primary: true,
                                destructive: false,
                                disabled: false,
                                disabled_key: Some("noFreeDevices".into()),
                                action: Some(
                                    UiActionSpec::remote("open_pool_form")
                                        .with_arg("mode", "create")
                                        .with_send_keys(["viewJson"]),
                                ),
                            }],
                        )],
                        otherwise: vec![],
                    },
                    UiNode::SectionHeader {
                        label: pick_zh_tw(lang, "ZFS Pools", "ZFS 存储池", "ZFS 儲存池").into(),
                        count_key: Some("poolCount".into()),
                    },
                    UiNode::ItemList {
                        id: "pool_list".into(),
                        items_key: "zfsPools".into(),
                        item_key: "name".into(),
                        title_field: "title".into(),
                        subtitle_field: Some("subtitle".into()),
                        subtitle_prefix: None,
                        subtitle_monospace: true,
                        badge_field: Some("badge".into()),
                        tag_field: Some("tag".into()),
                        meta_field: Some("meta".into()),
                        enabled_field: None,
                        toggle_action: None,
                        row_action: Some(
                            UiActionSpec::remote("open_pool")
                                .with_from_row("name", "name")
                                .with_send_keys(["viewJson"]),
                        ),
                        menu_actions: vec![
                            UiItemMenuAction {
                                label: pick_zh_tw(lang, "Manage", "管理", "管理").into(),
                                icon: Some("tune".into()),
                                destructive: false,
                                action: UiActionSpec::remote("open_pool")
                                    .with_from_row("name", "name")
                                    .with_send_keys(["viewJson"]),
                            },
                            UiItemMenuAction {
                                label: pick_zh_tw(lang, "Scrub", "校验 (Scrub)", "校驗 (Scrub)").into(),
                                icon: Some("play_arrow".into()),
                                destructive: false,
                                action: UiActionSpec::remote("scrub_pool").with_from_row("name", "name"),
                            },
                        ],
                        empty_text: Some(pick_zh_tw(lang, "No ZFS pools", "暂无 ZFS 存储池", "尚無 ZFS 儲存池").into()),
                        empty_icon: Some("layers".into()),
                    },
                ],
            },
        ],
    );

    let maintenance_tab = UiNode::column(
        10.0,
        vec![UiNode::ItemList {
            id: "maintenance_list".into(),
            items_key: "maintenanceTasks".into(),
            item_key: "id".into(),
            title_field: "title".into(),
            subtitle_field: Some("subtitle".into()),
            subtitle_prefix: None,
            subtitle_monospace: false,
            badge_field: Some("badge".into()),
            tag_field: None,
            meta_field: Some("meta".into()),
            enabled_field: None,
            toggle_action: None,
            row_action: Some(
                UiActionSpec::remote("open_schedule")
                    .with_from_row("taskId", "id")
                    .with_from_row("title", "title")
                    .with_from_row("every", "every")
                    .with_from_row("atTime", "atTime")
                    .with_from_row("day", "day"),
            ),
            menu_actions: vec![
                UiItemMenuAction {
                    label: pick_zh_tw(lang, "Edit schedule", "编辑计划", "編輯排程").into(),
                    icon: Some("schedule".into()),
                    destructive: false,
                    action: UiActionSpec::remote("open_schedule")
                        .with_from_row("taskId", "id")
                        .with_from_row("title", "title")
                        .with_from_row("every", "every")
                        .with_from_row("atTime", "atTime")
                        .with_from_row("day", "day"),
                },
                UiItemMenuAction {
                    label: pick_zh_tw(lang, "Run now", "立即运行", "立即執行").into(),
                    icon: Some("play_arrow".into()),
                    destructive: false,
                    action: UiActionSpec::remote("run_maintenance")
                        .with_from_row("taskId", "id"),
                },
            ],
            empty_text: Some(pick_zh_tw(lang, "Scheduled maintenance requires ServerBox Monitor.", "定时维护需要 ServerBox Monitor。", "排程維護需要 ServerBox Monitor。").into()),
            empty_icon: Some("schedule".into()),
        }],
    );

    let root = UiNode::column(
        12.0,
        vec![
            UiNode::Grid {
                columns: 3,
                spacing: Some(8.0),
                children: vec![
                    UiNode::Stat {
                        label: pick_zh_tw(lang, "Disks", "磁盘", "磁碟").into(),
                        value: String::new(),
                        value_key: Some("diskCountText".into()),
                        delta: None,
                        delta_key: Some("totalCapacityText".into()),
                        tone: None,
                    },
                    UiNode::Stat {
                        label: pick_zh_tw(lang, "Mounted", "已挂载", "已掛載").into(),
                        value: String::new(),
                        value_key: Some("mountedCountText".into()),
                        delta: None,
                        delta_key: Some("freeCountText".into()),
                        tone: None,
                    },
                    UiNode::Stat {
                        label: "RAID / ZFS".into(),
                        value: String::new(),
                        value_key: Some("arraysPoolsText".into()),
                        delta: None,
                        delta_key: Some("healthDeltaText".into()),
                        tone: None,
                    },
                ],
            },
            UiNode::Cond {
                key: "smartLocked".into(),
                equals: None,
                truthy: Some(true),
                then: vec![UiNode::Banner {
                    icon: Some("lock".into()),
                    label: "SMART".into(),
                    title: pick_zh_tw(lang, "Root privileges required to read SMART disk health", "读取 SMART 磁盘健康状态需要 root 权限", "讀取 SMART 磁碟健康狀態需要 root 權限").into(),
                    title_key: None,
                    trailing: Some(pick_zh_tw(lang, "Read SMART", "读取 SMART", "讀取 SMART").into()),
                    trailing_key: None,
                    monospace: false,
                    tone: Some(UiTone::Warning),
                    action: Some(
                        UiActionSpec::remote("load_health").with_send_keys(["viewJson"]),
                    ),
                }],
                otherwise: vec![],
            },
            UiNode::Cond {
                key: "activityNotice".into(),
                equals: None,
                truthy: Some(true),
                then: vec![UiNode::Banner {
                    icon: Some("info".into()),
                    label: pick_zh_tw(lang, "ACTIVE", "进行中", "進行中").into(),
                    title: String::new(),
                    title_key: Some("activityNotice".into()),
                    trailing: Some(pick_zh_tw(lang, "Refresh", "刷新", "重新整理").into()),
                    trailing_key: None,
                    monospace: false,
                    tone: Some(UiTone::Info),
                    action: Some(UiActionSpec::remote("load")),
                }],
                otherwise: vec![],
            },
            UiNode::Cond {
                key: "unsupportedText".into(),
                equals: None,
                truthy: Some(true),
                then: vec![UiNode::Empty {
                    title: pick_zh_tw(lang, "Unavailable", "不可用", "無法使用").into(),
                    subtitle: None,
                    subtitle_key: Some("unsupportedText".into()),
                    icon: Some("storage".into()),
                    action_label: None,
                    action: None,
                }],
                otherwise: vec![
                    UiNode::Tabs {
                        id: "storage_tabs".into(),
                        selected: "disks".into(),
                        bind: Some("tab".into()),
                        options: vec![
                            UiOption::new("disks", pick_zh_tw(lang, "Disks", "磁盘", "磁碟")),
                            UiOption::new("raid", "RAID"),
                            UiOption::new("zfs", "ZFS"),
                            UiOption::new("maintenance", pick_zh_tw(lang, "Maintenance", "维护", "維護")),
                        ],
                        action: None,
                    },
                    UiNode::Cond {
                        key: "tab".into(),
                        equals: Some(json!("disks")),
                        truthy: None,
                        then: vec![disks_tab],
                        otherwise: vec![],
                    },
                    UiNode::Cond {
                        key: "tab".into(),
                        equals: Some(json!("raid")),
                        truthy: None,
                        then: vec![raid_tab],
                        otherwise: vec![],
                    },
                    UiNode::Cond {
                        key: "tab".into(),
                        equals: Some(json!("zfs")),
                        truthy: None,
                        then: vec![zfs_tab],
                        otherwise: vec![],
                    },
                    UiNode::Cond {
                        key: "tab".into(),
                        equals: Some(json!("maintenance")),
                        truthy: None,
                        then: vec![maintenance_tab],
                        otherwise: vec![],
                    },
                ],
            },
        ],
    );

    // -------------------------------------------------------------------------
    // Sheets
    // -------------------------------------------------------------------------

    let disk_detail_sheet = UiSheetSpec {
        title: pick_zh_tw(lang, "Disk · {{detailTitle}}", "磁盘 · {{detailTitle}}", "磁碟 · {{detailTitle}}").into(),
        body: UiNode::column(
            10.0,
            vec![
                UiNode::Text {
                    text: String::new(),
                    text_key: Some("detailSummary".into()),
                    style: Some("body".into()),
                    monospace: true,
                    tone: None,
                },
                UiNode::row(
                    8.0,
                    vec![
                        UiNode::Cond {
                            key: "detailCanSmart".into(),
                            equals: None,
                            truthy: Some(true),
                            then: vec![
                                UiNode::Button {
                                    id: "disk_smart_short".into(),
                                    label: pick_zh_tw(lang, "Short SMART", "SMART 快速", "SMART 快速").into(),
                                    icon: Some("play_arrow".into()),
                                    primary: false,
                                    destructive: false,
                                    disabled: false,
                                    disabled_key: None,
                                    action: Some(
                                        UiActionSpec::remote("smart_test")
                                            .with_arg("long", false)
                                            .with_arg("fromSheet", true)
                                            .with_send_keys(["activeDevice"]),
                                    ),
                                },
                                UiNode::Button {
                                    id: "disk_smart_long".into(),
                                    label: pick_zh_tw(lang, "Long SMART", "SMART 完整", "SMART 完整").into(),
                                    icon: Some("schedule".into()),
                                    primary: false,
                                    destructive: false,
                                    disabled: false,
                                    disabled_key: None,
                                    action: Some(
                                        UiActionSpec::remote("smart_test")
                                            .with_arg("long", true)
                                            .with_arg("fromSheet", true)
                                            .with_send_keys(["activeDevice"]),
                                    ),
                                },
                            ],
                            otherwise: vec![],
                        },
                        UiNode::Cond {
                            key: "detailCanPartition".into(),
                            equals: None,
                            truthy: Some(true),
                            then: vec![UiNode::Button {
                                id: "disk_init_gpt".into(),
                                label: pick_zh_tw(lang, "Initialize GPT", "初始化 GPT", "初始化 GPT").into(),
                                icon: Some("storage".into()),
                                primary: false,
                                destructive: true,
                                disabled: false,
                                disabled_key: None,
                                action: Some(
                                    UiActionSpec::remote("prepare_confirm")
                                        .with_arg("op", "partition")
                                        .with_send_keys(["activeDevice"]),
                                ),
                            }],
                            otherwise: vec![],
                        },
                        UiNode::Cond {
                            key: "detailCanFormat".into(),
                            equals: None,
                            truthy: Some(true),
                            then: vec![UiNode::Button {
                                id: "disk_format_btn".into(),
                                label: pick_zh_tw(lang, "Format", "格式化", "格式化").into(),
                                icon: Some("delete".into()),
                                primary: false,
                                destructive: true,
                                disabled: false,
                                disabled_key: None,
                                action: Some(
                                    UiActionSpec::remote("open_format")
                                        .with_send_keys(["activeDevice", "viewJson"]),
                                ),
                            }],
                            otherwise: vec![],
                        },
                    ],
                ),
                UiNode::Cond {
                    key: "hasSmartAttrs".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![
                        UiNode::SectionHeader {
                            label: pick_zh_tw(lang, "SMART Attributes", "SMART 属性", "SMART 屬性").into(),
                            count_key: None,
                        },
                        UiNode::DataTable {
                            id: "smart_attrs_table".into(),
                            items_key: "smartAttrs".into(),
                            item_key: "key".into(),
                            columns: vec![
                                UiDataColumn::new("name", pick_zh_tw(lang, "Attribute", "属性", "屬性")).flex(3),
                                UiDataColumn::new("value", pick_zh_tw(lang, "Val", "值", "值")).numeric().hide_on_narrow(),
                                UiDataColumn::new("thresh", pick_zh_tw(lang, "Thr", "阈值", "閾值")).numeric().hide_on_narrow(),
                                UiDataColumn::new("raw", pick_zh_tw(lang, "Raw", "原始值", "原始值")).flex(2).monospace(),
                                UiDataColumn::new("status", pick_zh_tw(lang, "Status", "状态", "狀態")).badge(),
                            ],
                            sort_key_bind: None,
                            sort_desc_bind: None,
                            row_action: None,
                            empty_text: Some(pick_zh_tw(lang, "No SMART attributes", "无 SMART 属性", "無 SMART 屬性").into()),
                            dense: true,
                        },
                    ],
                    otherwise: vec![],
                },
                UiNode::Cond {
                    key: "hasSmartTests".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![
                        UiNode::SectionHeader {
                            label: pick_zh_tw(lang, "Self-test History", "自检历史", "自檢歷史").into(),
                            count_key: None,
                        },
                        UiNode::LogView {
                            lines: vec![],
                            lines_key: Some("smartTests".into()),
                        },
                    ],
                    otherwise: vec![],
                },
            ],
        ),
        submit_label: None,
        submit_action: None,
        destructive: false,
    };

    let volume_detail_sheet = UiSheetSpec {
        title: pick_zh_tw(lang, "Volume · {{detailTitle}}", "卷 · {{detailTitle}}", "卷 · {{detailTitle}}").into(),
        body: UiNode::column(
            10.0,
            vec![
                UiNode::Text {
                    text: String::new(),
                    text_key: Some("detailSummary".into()),
                    style: Some("body".into()),
                    monospace: true,
                    tone: None,
                },
                UiNode::Cond {
                    key: "volCanMount".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::Button {
                        id: "vol_mount_btn".into(),
                        label: pick_zh_tw(lang, "Mount filesystem", "挂载文件系统", "掛載檔案系統").into(),
                        icon: Some("folder".into()),
                        primary: true,
                        destructive: false,
                        disabled: false,
                        disabled_key: None,
                        action: Some(
                            UiActionSpec::remote("open_mount")
                                .with_send_keys(["activeDevice", "viewJson"]),
                        ),
                    }],
                    otherwise: vec![],
                },
                UiNode::Cond {
                    key: "volCanUnmount".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::Button {
                        id: "vol_unmount_btn".into(),
                        label: pick_zh_tw(lang, "Unmount", "卸载", "卸載").into(),
                        icon: Some("stop".into()),
                        primary: false,
                        destructive: true,
                        disabled: false,
                        disabled_key: None,
                        action: Some(
                            UiActionSpec::remote("exec_direct")
                                .with_arg("op", "unmount")
                                .with_send_keys(["activeDevice", "mountPoint"])
                                .with_confirm(UiConfirmSpec {
                                    title: pick_zh_tw(lang, "Unmount filesystem?", "卸载文件系统？", "卸載檔案系統？").into(),
                                    message: pick_zh_tw(
                                        lang,
                                        "Unmounts this volume and removes its matching /etc/fstab entry.",
                                        "卸载此卷并移除对应的 /etc/fstab 条目。",
                                        "卸載此卷並移除對應的 /etc/fstab 項目。",
                                    )
                                    .into(),
                                    confirm_label: Some(pick_zh_tw(lang, "Unmount", "卸载", "卸載").into()),
                                    destructive: true,
                                }),
                        ),
                    }],
                    otherwise: vec![],
                },
                UiNode::Cond {
                    key: "volCanUnlock".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::Button {
                        id: "vol_unlock_btn".into(),
                        label: pick_zh_tw(lang, "Unlock LUKS", "解锁 LUKS", "解鎖 LUKS").into(),
                        icon: Some("key".into()),
                        primary: true,
                        destructive: false,
                        disabled: false,
                        disabled_key: None,
                        action: Some(
                            UiActionSpec::remote("open_unlock").with_send_keys(["activeDevice"]),
                        ),
                    }],
                    otherwise: vec![],
                },
                UiNode::Cond {
                    key: "volCanLock".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::Button {
                        id: "vol_lock_btn".into(),
                        label: pick_zh_tw(lang, "Lock LUKS", "锁定 LUKS", "鎖定 LUKS").into(),
                        icon: Some("lock".into()),
                        primary: false,
                        destructive: false,
                        disabled: false,
                        disabled_key: None,
                        action: Some(
                            UiActionSpec::remote("exec_direct")
                                .with_arg("op", "lock")
                                .with_send_keys(["activeDevice"])
                                .with_confirm(UiConfirmSpec {
                                    title: pick_zh_tw(lang, "Lock LUKS container?", "锁定 LUKS 容器？", "鎖定 LUKS 容器？").into(),
                                    message: pick_zh_tw(
                                        lang,
                                        "Closes the unlocked dm-crypt mapping for this device.",
                                        "关闭此设备已解锁的 dm-crypt 映射。",
                                        "關閉此裝置已解鎖的 dm-crypt 對應。",
                                    )
                                    .into(),
                                    confirm_label: Some(pick_zh_tw(lang, "Lock", "锁定", "鎖定").into()),
                                    destructive: true,
                                }),
                        ),
                    }],
                    otherwise: vec![],
                },
                UiNode::Cond {
                    key: "volCanGrowPart".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::Button {
                        id: "vol_grow_part_btn".into(),
                        label: pick_zh_tw(lang, "Grow partition to fill disk", "扩展分区以占满磁盘", "擴展分割區以填滿磁碟").into(),
                        icon: Some("add".into()),
                        primary: false,
                        destructive: false,
                        disabled: false,
                        disabled_key: None,
                        action: Some(
                            UiActionSpec::remote("exec_direct")
                                .with_arg("op", "grow_partition")
                                .with_send_keys(["activeDevice"])
                                .with_confirm(UiConfirmSpec {
                                    title: pick_zh_tw(lang, "Grow partition?", "扩展分区？", "擴展分割區？").into(),
                                    message: pick_zh_tw(
                                        lang,
                                        "Modifies the partition table using sfdisk to extend this partition to fill free space.",
                                        "使用 sfdisk 修改分区表，将此分区扩展至可用空间。",
                                        "使用 sfdisk 修改分割區表，將此分割區擴展至可用空間。",
                                    )
                                    .into(),
                                    confirm_label: Some(pick_zh_tw(lang, "Grow", "扩展", "擴展").into()),
                                    destructive: true,
                                }),
                        ),
                    }],
                    otherwise: vec![],
                },
                UiNode::Cond {
                    key: "volCanExpandFs".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::Button {
                        id: "vol_expand_fs_btn".into(),
                        label: pick_zh_tw(lang, "Expand filesystem online", "在线扩展文件系统", "線上擴展檔案系統").into(),
                        icon: Some("add".into()),
                        primary: false,
                        destructive: false,
                        disabled: false,
                        disabled_key: None,
                        action: Some(
                            UiActionSpec::remote("exec_direct")
                                .with_arg("op", "expand_fs")
                                .with_send_keys(["activeDevice"]),
                        ),
                    }],
                    otherwise: vec![],
                },
                UiNode::Cond {
                    key: "detailCanFormat".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::Button {
                        id: "vol_format_btn".into(),
                        label: pick_zh_tw(lang, "Format volume", "格式化卷", "格式化卷").into(),
                        icon: Some("delete".into()),
                        primary: false,
                        destructive: true,
                        disabled: false,
                        disabled_key: None,
                        action: Some(
                            UiActionSpec::remote("open_format")
                                .with_send_keys(["activeDevice", "viewJson"]),
                        ),
                    }],
                    otherwise: vec![],
                },
            ],
        ),
        submit_label: None,
        submit_action: None,
        destructive: false,
    };

    let mount_sheet = UiSheetSpec {
        title: pick_zh_tw(lang, "Mount {{activeDevice}}", "挂载 {{activeDevice}}", "掛載 {{activeDevice}}").into(),
        body: UiNode::column(
            10.0,
            vec![
                UiNode::KvRow {
                    label: pick_zh_tw(lang, "Device", "设备", "裝置").into(),
                    value: String::new(),
                    value_key: Some("activeDevice".into()),
                    monospace: true,
                },
                UiNode::Input {
                    id: "mount_path_input".into(),
                    label: Some(pick_zh_tw(lang, "Mountpoint", "挂载点", "掛載點").into()),
                    placeholder: Some("/mnt/data".into()),
                    value: String::new(),
                    bind: Some("mountPoint".into()),
                    obscure: false,
                },
                UiNode::Switch {
                    id: "mount_persist_switch".into(),
                    label: pick_zh_tw(lang, "Mount on boot (/etc/fstab)", "开机自动挂载 (/etc/fstab)", "開機自動掛載 (/etc/fstab)").into(),
                    subtitle: Some(pick_zh_tw(lang, "Uses UUID with defaults,nofail", "使用 UUID 及 defaults,nofail", "使用 UUID 及 defaults,nofail").into()),
                    value: true,
                    bind: Some("mountPersist".into()),
                    action: None,
                },
                UiNode::Switch {
                    id: "mount_own_switch".into(),
                    label: pick_zh_tw(lang, "Assign ownership to current user", "将所有权分配给当前用户", "將擁有權指派給目前使用者").into(),
                    subtitle: Some(pick_zh_tw(lang, "Runs chown to sudo caller on mountpoint", "在挂载点上 chown 给 sudo 调用者", "在掛載點上 chown 給 sudo 呼叫者").into()),
                    value: false,
                    bind: Some("mountOwn".into()),
                    action: None,
                },
            ],
        ),
        submit_label: Some(pick_zh_tw(lang, "Mount", "挂载", "掛載").into()),
        submit_action: Some(
            UiActionSpec::remote("exec_direct")
                .with_arg("op", "mount")
                .with_send_keys(["activeDevice", "mountPoint", "mountPersist", "mountOwn"]),
        ),
        destructive: false,
    };

    let format_sheet = UiSheetSpec {
        title: pick_zh_tw(lang, "Format {{activeDevice}}", "格式化 {{activeDevice}}", "格式化 {{activeDevice}}").into(),
        body: UiNode::column(
            10.0,
            vec![
                UiNode::Banner {
                    icon: Some("warning".into()),
                    label: pick_zh_tw(lang, "DESTRUCTIVE", "危险操作", "危險操作").into(),
                    title: pick_zh_tw(
                        lang,
                        "Formatting erases all existing data on this device",
                        "格式化将清除此设备上的所有现有数据",
                        "格式化將清除此裝置上的所有現有資料",
                    )
                    .into(),
                    title_key: None,
                    trailing: None,
                    trailing_key: None,
                    monospace: false,
                    tone: Some(UiTone::Danger),
                    action: None,
                },
                UiNode::Select {
                    id: "format_fs_select".into(),
                    label: Some(pick_zh_tw(lang, "Filesystem", "文件系统", "檔案系統").into()),
                    value: "ext4".into(),
                    bind: Some("formatFs".into()),
                    options: vec![
                        UiOption::new("ext4", "ext4"),
                        UiOption::new("xfs", "xfs"),
                        UiOption::new("btrfs", "btrfs"),
                    ],
                    action: None,
                },
                UiNode::Input {
                    id: "format_label_input".into(),
                    label: Some(pick_zh_tw(lang, "Label (optional)", "卷标（可选）", "標籤（選填）").into()),
                    placeholder: Some(
                        pick_zh_tw(
                            lang,
                            "1-16 chars (12 for xfs): letters, digits, _ -",
                            "1-16 字符（xfs 最多 12）：字母、数字、_ -",
                            "1-16 字元（xfs 最多 12）：字母、數字、_ -",
                        )
                        .into(),
                    ),
                    value: String::new(),
                    bind: Some("formatLabel".into()),
                    obscure: false,
                },
                UiNode::Cond {
                    key: "hasCryptsetup".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::Switch {
                        id: "format_encrypt_switch".into(),
                        label: pick_zh_tw(lang, "Encrypt with LUKS2", "使用 LUKS2 加密", "使用 LUKS2 加密").into(),
                        subtitle: Some(
                            pick_zh_tw(
                                lang,
                                "Creates a LUKS2 container before formatting",
                                "格式化前先创建 LUKS2 容器",
                                "格式化前先建立 LUKS2 容器",
                            )
                            .into(),
                        ),
                        value: false,
                        bind: Some("formatEncrypt".into()),
                        action: None,
                    }],
                    otherwise: vec![],
                },
                UiNode::Cond {
                    key: "formatEncrypt".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![
                        UiNode::Input {
                            id: "format_pass_input".into(),
                            label: Some(pick_zh_tw(lang, "LUKS passphrase (8–512 chars)", "LUKS 密码（8–512 字符）", "LUKS 密碼（8–512 字元）").into()),
                            placeholder: Some(pick_zh_tw(lang, "Enter passphrase", "输入密码", "輸入密碼").into()),
                            value: String::new(),
                            bind: Some("secretPass".into()),
                            obscure: true,
                        },
                        UiNode::Input {
                            id: "format_pass_confirm_input".into(),
                            label: Some(pick_zh_tw(lang, "Confirm passphrase", "确认密码", "確認密碼").into()),
                            placeholder: Some(pick_zh_tw(lang, "Re-enter passphrase", "再次输入密码", "再次輸入密碼").into()),
                            value: String::new(),
                            bind: Some("secretPassConfirm".into()),
                            obscure: true,
                        },
                    ],
                    otherwise: vec![],
                },
            ],
        ),
        submit_label: Some(pick_zh_tw(lang, "Continue", "继续", "繼續").into()),
        submit_action: Some(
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
        ),
        destructive: true,
    };

    let unlock_sheet = UiSheetSpec {
        title: pick_zh_tw(lang, "Unlock {{activeDevice}}", "解锁 {{activeDevice}}", "解鎖 {{activeDevice}}").into(),
        body: UiNode::column(
            10.0,
            vec![
                UiNode::KvRow {
                    label: pick_zh_tw(lang, "LUKS container", "LUKS 容器", "LUKS 容器").into(),
                    value: String::new(),
                    value_key: Some("activeDevice".into()),
                    monospace: true,
                },
                UiNode::Input {
                    id: "unlock_pass_input".into(),
                    label: Some(pick_zh_tw(lang, "Passphrase", "密码", "密碼").into()),
                    placeholder: Some(pick_zh_tw(lang, "Enter LUKS passphrase", "输入 LUKS 密码", "輸入 LUKS 密碼").into()),
                    value: String::new(),
                    bind: Some("secretPass".into()),
                    obscure: true,
                },
            ],
        ),
        submit_label: Some(pick_zh_tw(lang, "Unlock", "解锁", "解鎖").into()),
        submit_action: Some(
            UiActionSpec::remote("exec_direct")
                .with_arg("op", "unlock")
                .with_send_keys(["activeDevice", "secretPass"]),
        ),
        destructive: false,
    };

    let raid_detail_sheet = UiSheetSpec {
        title: "RAID · /dev/{{activeArray}}".into(),
        body: UiNode::column(
            10.0,
            vec![
                UiNode::Text {
                    text: String::new(),
                    text_key: Some("detailSummary".into()),
                    style: Some("body".into()),
                    monospace: true,
                    tone: None,
                },
                UiNode::row(
                    8.0,
                    vec![
                        UiNode::Button {
                            id: "raid_add_btn".into(),
                            label: pick_zh_tw(lang, "Add device", "添加设备", "新增裝置").into(),
                            icon: Some("add".into()),
                            primary: false,
                            destructive: false,
                            disabled: false,
                            disabled_key: Some("noFreeDevices".into()),
                            action: Some(
                                UiActionSpec::remote("open_pick_device")
                                    .with_arg("mode", "add_to_raid")
                                    .with_send_keys(["activeArray", "viewJson"]),
                            ),
                        },
                UiNode::Cond {
                    key: "detailCanSmart".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::Button {
                        id: "raid_grow_btn".into(),
                        label: pick_zh_tw(lang, "Grow RAID", "扩展 RAID", "擴展 RAID").into(),
                        icon: Some("add".into()),
                        primary: false,
                        destructive: false,
                        disabled: false,
                        disabled_key: Some("noFreeDevices".into()),
                        action: Some(
                            UiActionSpec::remote("open_pick_device")
                                .with_arg("mode", "grow_raid")
                                .with_send_keys(["activeArray", "viewJson"]),
                        ),
                    }],
                    otherwise: vec![],
                },
                        UiNode::Button {
                            id: "raid_delete_btn".into(),
                            label: pick_zh_tw(lang, "Delete RAID", "删除 RAID", "刪除 RAID").into(),
                            icon: Some("delete".into()),
                            primary: false,
                            destructive: true,
                            disabled: false,
                            disabled_key: None,
                            action: Some(
                                UiActionSpec::remote("prepare_confirm")
                                    .with_arg("op", "delete_raid")
                                    .with_send_keys(["activeArray"]),
                            ),
                        },
                    ],
                ),
                UiNode::SectionHeader {
                    label: pick_zh_tw(lang, "Members (tap to remove)", "成员（点击移除）", "成員（點擊移除）").into(),
                    count_key: None,
                },
                UiNode::ItemList {
                    id: "raid_members_list".into(),
                    items_key: "detailRows".into(),
                    item_key: "name".into(),
                    title_field: "title".into(),
                    subtitle_field: Some("subtitle".into()),
                    subtitle_prefix: None,
                    subtitle_monospace: true,
                    badge_field: Some("badge".into()),
                    tag_field: None,
                    meta_field: None,
                    enabled_field: None,
                    toggle_action: None,
                    row_action: Some(
                        UiActionSpec::remote("prepare_confirm")
                            .with_arg("op", "remove_from_raid")
                            .with_from_row("device", "path")
                            .with_send_keys(["activeArray"]),
                    ),
                    menu_actions: vec![],
                    empty_text: Some(pick_zh_tw(lang, "No members", "无成员", "無成員").into()),
                    empty_icon: Some("storage".into()),
                },
            ],
        ),
        submit_label: None,
        submit_action: None,
        destructive: false,
    };

    let create_raid_sheet = UiSheetSpec {
        title: pick_zh_tw(lang, "Create Software RAID", "创建软件 RAID", "建立軟體 RAID").into(),
        body: UiNode::column(
            10.0,
            vec![
                UiNode::Input {
                    id: "raid_name_input".into(),
                    label: Some(pick_zh_tw(lang, "Array name (e.g. md0)", "阵列名称（例如 md0）", "陣列名稱（例如 md0）").into()),
                    placeholder: Some("md0".into()),
                    value: String::new(),
                    bind: Some("formName".into()),
                    obscure: false,
                },
                UiNode::Select {
                    id: "raid_level_select".into(),
                    label: Some(pick_zh_tw(lang, "RAID level", "RAID 级别", "RAID 等級").into()),
                    value: "1".into(),
                    bind: Some("formLayout".into()),
                    options: vec![
                        UiOption::new("0", pick_zh_tw(lang, "RAID 0 — Stripe (min 2 disks)", "RAID 0 — 条带（至少 2 盘）", "RAID 0 — 條帶（至少 2 顆）")),
                        UiOption::new("1", pick_zh_tw(lang, "RAID 1 — Mirror (min 2 disks)", "RAID 1 — 镜像（至少 2 盘）", "RAID 1 — 鏡像（至少 2 顆）")),
                        UiOption::new("5", pick_zh_tw(lang, "RAID 5 — Single parity (min 3 disks)", "RAID 5 — 单校验（至少 3 盘）", "RAID 5 — 單同位（至少 3 顆）")),
                        UiOption::new("6", pick_zh_tw(lang, "RAID 6 — Double parity (min 4 disks)", "RAID 6 — 双校验（至少 4 盘）", "RAID 6 — 雙同位（至少 4 顆）")),
                        UiOption::new("10", pick_zh_tw(lang, "RAID 10 — Striped mirrors (min 4 disks)", "RAID 10 — 条带镜像（至少 4 盘）", "RAID 10 — 條帶鏡像（至少 4 顆）")),
                    ],
                    action: None,
                },
                UiNode::KvRow {
                    label: pick_zh_tw(lang, "Selected devices", "已选设备", "已選裝置").into(),
                    value: String::new(),
                    value_key: Some("selectedSummary".into()),
                    monospace: true,
                },
                UiNode::ItemList {
                    id: "raid_free_devices".into(),
                    items_key: "pickerRows".into(),
                    item_key: "path".into(),
                    title_field: "title".into(),
                    subtitle_field: Some("subtitle".into()),
                    subtitle_prefix: None,
                    subtitle_monospace: true,
                    badge_field: Some("badge".into()),
                    tag_field: None,
                    meta_field: Some("meta".into()),
                    enabled_field: Some("selected".into()),
                    toggle_action: Some(
                        UiActionSpec::remote("toggle_device")
                            .with_from_row("path", "path")
                            .with_send_keys(["selectedDevices", "viewJson"]),
                    ),
                    row_action: None,
                    menu_actions: vec![],
                    empty_text: Some(pick_zh_tw(lang, "No free devices available", "无可用空闲设备", "無可用空閒裝置").into()),
                    empty_icon: Some("storage".into()),
                },
            ],
        ),
        submit_label: Some(pick_zh_tw(lang, "Continue", "继续", "繼續").into()),
        submit_action: Some(
            UiActionSpec::remote("prepare_confirm")
                .with_arg("op", "create_raid")
                .with_send_keys(["formName", "formLayout", "selectedDevices"]),
        ),
        destructive: true,
    };

    let pool_detail_sheet = UiSheetSpec {
        title: pick_zh_tw(lang, "ZFS Pool · {{activePool}}", "ZFS 存储池 · {{activePool}}", "ZFS 儲存池 · {{activePool}}").into(),
        body: UiNode::column(
            10.0,
            vec![
                UiNode::Text {
                    text: String::new(),
                    text_key: Some("detailSummary".into()),
                    style: Some("body".into()),
                    monospace: true,
                    tone: None,
                },
                UiNode::row(
                    8.0,
                    vec![
                        UiNode::Button {
                            id: "pool_scrub_btn".into(),
                            label: pick_zh_tw(lang, "Scrub", "校验", "校驗").into(),
                            icon: Some("play_arrow".into()),
                            primary: false,
                            destructive: false,
                            disabled: false,
                            disabled_key: None,
                            action: Some(
                                UiActionSpec::remote("scrub_pool")
                                    .with_arg("fromSheet", true)
                                    .with_send_keys(["activePool"]),
                            ),
                        },
                        UiNode::Button {
                            id: "pool_add_vdev_btn".into(),
                            label: pick_zh_tw(lang, "Add vdev", "添加 vdev", "新增 vdev").into(),
                            icon: Some("add".into()),
                            primary: false,
                            destructive: false,
                            disabled: false,
                            disabled_key: Some("noFreeDevices".into()),
                            action: Some(
                                UiActionSpec::remote("open_pool_form")
                                    .with_arg("mode", "add_vdev")
                                    .with_arg("fromSheet", true)
                                    .with_send_keys(["activePool", "viewJson"]),
                            ),
                        },
                        UiNode::Button {
                            id: "pool_add_spare_btn".into(),
                            label: pick_zh_tw(lang, "Add spare", "添加热备盘", "新增備援磁碟").into(),
                            icon: Some("add".into()),
                            primary: false,
                            destructive: false,
                            disabled: false,
                            disabled_key: Some("noFreeDevices".into()),
                            action: Some(
                                UiActionSpec::remote("open_pick_device")
                                    .with_arg("mode", "add_spare")
                                    .with_send_keys(["activePool", "viewJson"]),
                            ),
                        },
                        UiNode::Button {
                            id: "pool_destroy_btn".into(),
                            label: pick_zh_tw(lang, "Destroy", "销毁", "銷毀").into(),
                            icon: Some("delete".into()),
                            primary: false,
                            destructive: true,
                            disabled: false,
                            disabled_key: None,
                            action: Some(
                                UiActionSpec::remote("prepare_confirm")
                                    .with_arg("op", "destroy_pool")
                                    .with_send_keys(["activePool"]),
                            ),
                        },
                    ],
                ),
                UiNode::SectionHeader {
                    label: pick_zh_tw(lang, "Vdevs & Devices (tap device for actions)", "Vdev 与设备（点击设备操作）", "Vdev 與裝置（點擊裝置操作）").into(),
                    count_key: None,
                },
                UiNode::ItemList {
                    id: "pool_vdevs_list".into(),
                    items_key: "detailRows".into(),
                    item_key: "key".into(),
                    title_field: "title".into(),
                    subtitle_field: Some("subtitle".into()),
                    subtitle_prefix: None,
                    subtitle_monospace: true,
                    badge_field: Some("badge".into()),
                    tag_field: Some("tag".into()),
                    meta_field: Some("meta".into()),
                    enabled_field: None,
                    toggle_action: None,
                    row_action: Some(
                        UiActionSpec::remote("open_vdev")
                            .with_from_row("vdev", "name")
                            .with_from_row("canReplace", "canReplace")
                            .with_from_row("canAttach", "canAttach")
                            .with_from_row("canRemove", "canRemove")
                            .with_from_row("canOnline", "canOnline")
                            .with_from_row("summary", "summary")
                            .with_send_keys(["activePool"]),
                    ),
                    menu_actions: vec![],
                    empty_text: Some(pick_zh_tw(lang, "No vdevs reported", "未报告 vdev", "未回報 vdev").into()),
                    empty_icon: Some("layers".into()),
                },
            ],
        ),
        submit_label: None,
        submit_action: None,
        destructive: false,
    };

    let vdev_detail_sheet = UiSheetSpec {
        title: pick_zh_tw(lang, "Device · {{activeVdev}}", "设备 · {{activeVdev}}", "裝置 · {{activeVdev}}").into(),
        body: UiNode::column(
            10.0,
            vec![
                UiNode::Text {
                    text: String::new(),
                    text_key: Some("detailSummary".into()),
                    style: Some("body".into()),
                    monospace: true,
                    tone: None,
                },
                UiNode::Cond {
                    key: "volCanMount".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::Button {
                        id: "vdev_replace_btn".into(),
                        label: pick_zh_tw(lang, "Replace with free device", "使用空闲设备替换", "使用空閒裝置取代").into(),
                        icon: Some("refresh".into()),
                        primary: false,
                        destructive: true,
                        disabled: false,
                        disabled_key: Some("noFreeDevices".into()),
                        action: Some(
                            UiActionSpec::remote("open_pick_device")
                                .with_arg("mode", "replace_in_pool")
                                .with_send_keys(["activePool", "activeVdev", "viewJson"]),
                        ),
                    }],
                    otherwise: vec![],
                },
                UiNode::Cond {
                    key: "volCanUnmount".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::Button {
                        id: "vdev_attach_btn".into(),
                        label: pick_zh_tw(lang, "Attach mirror device", "挂载镜像设备", "附加鏡像裝置").into(),
                        icon: Some("add".into()),
                        primary: false,
                        destructive: true,
                        disabled: false,
                        disabled_key: Some("noFreeDevices".into()),
                        action: Some(
                            UiActionSpec::remote("open_pick_device")
                                .with_arg("mode", "attach_to_pool")
                                .with_send_keys(["activePool", "activeVdev", "viewJson"]),
                        ),
                    }],
                    otherwise: vec![],
                },
                UiNode::Cond {
                    key: "volCanUnlock".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::Button {
                        id: "vdev_online_btn".into(),
                        label: pick_zh_tw(lang, "Bring online (-e)", "上线 (-e)", "上線 (-e)").into(),
                        icon: Some("play_arrow".into()),
                        primary: true,
                        destructive: false,
                        disabled: false,
                        disabled_key: None,
                        action: Some(
                            UiActionSpec::remote("exec_direct")
                                .with_arg("op", "online_in_pool")
                                .with_send_keys(["activePool", "activeVdev"]),
                        ),
                    }],
                    otherwise: vec![],
                },
                UiNode::Cond {
                    key: "volCanLock".into(),
                    equals: None,
                    truthy: Some(true),
                    then: vec![UiNode::Button {
                        id: "vdev_remove_btn".into(),
                        label: pick_zh_tw(lang, "Remove from pool", "从存储池移除", "從儲存池移除").into(),
                        icon: Some("delete".into()),
                        primary: false,
                        destructive: true,
                        disabled: false,
                        disabled_key: None,
                        action: Some(
                            UiActionSpec::remote("exec_direct")
                                .with_arg("op", "remove_from_pool")
                                .with_send_keys(["activePool", "activeVdev"])
                                .with_confirm(UiConfirmSpec {
                                    title: pick_zh_tw(lang, "Remove device from ZFS pool?", "从 ZFS 存储池移除设备？", "從 ZFS 儲存池移除裝置？").into(),
                                    message: pick_zh_tw(
                                        lang,
                                        "Removes this vdev from the ZFS pool. This operation cannot be undone.",
                                        "从 ZFS 存储池移除此 vdev，此操作不可撤销。",
                                        "從 ZFS 儲存池移除此 vdev，此操作無法復原。",
                                    )
                                    .into(),
                                    confirm_label: Some(pick_zh_tw(lang, "Remove", "移除", "移除").into()),
                                    destructive: true,
                                }),
                        ),
                    }],
                    otherwise: vec![],
                },
            ],
        ),
        submit_label: None,
        submit_action: None,
        destructive: false,
    };

    let pool_vdev_sheet = UiSheetSpec {
        title: "{{pickTitle}}".into(),
        body: UiNode::column(
            10.0,
            vec![
                UiNode::Cond {
                    key: "pickMode".into(),
                    equals: Some(json!("create")),
                    truthy: None,
                    then: vec![UiNode::Input {
                        id: "pool_name_input".into(),
                        label: Some(pick_zh_tw(lang, "Pool name", "存储池名称", "儲存池名稱").into()),
                        placeholder: Some("tank".into()),
                        value: String::new(),
                        bind: Some("formName".into()),
                        obscure: false,
                    }],
                    otherwise: vec![UiNode::KvRow {
                        label: pick_zh_tw(lang, "Pool", "存储池", "儲存池").into(),
                        value: String::new(),
                        value_key: Some("activePool".into()),
                        monospace: true,
                    }],
                },
                UiNode::Select {
                    id: "pool_layout_select".into(),
                    label: Some(pick_zh_tw(lang, "Vdev layout", "Vdev 布局", "Vdev 配置").into()),
                    value: "mirror".into(),
                    bind: Some("formLayout".into()),
                    options: vec![
                        UiOption::new("stripe", pick_zh_tw(lang, "Stripe (min 1 disk)", "条带（至少 1 盘）", "條帶（至少 1 顆）")),
                        UiOption::new("mirror", pick_zh_tw(lang, "Mirror (min 2 disks)", "镜像（至少 2 盘）", "鏡像（至少 2 顆）")),
                        UiOption::new("raidz1", pick_zh_tw(lang, "RAIDZ1 (min 3 disks)", "RAIDZ1（至少 3 盘）", "RAIDZ1（至少 3 顆）")),
                        UiOption::new("raidz2", pick_zh_tw(lang, "RAIDZ2 (min 4 disks)", "RAIDZ2（至少 4 盘）", "RAIDZ2（至少 4 顆）")),
                        UiOption::new("raidz3", pick_zh_tw(lang, "RAIDZ3 (min 5 disks)", "RAIDZ3（至少 5 盘）", "RAIDZ3（至少 5 顆）")),
                    ],
                    action: None,
                },
                UiNode::KvRow {
                    label: pick_zh_tw(lang, "Selected devices", "已选设备", "已選裝置").into(),
                    value: String::new(),
                    value_key: Some("selectedSummary".into()),
                    monospace: true,
                },
                UiNode::ItemList {
                    id: "pool_free_devices".into(),
                    items_key: "pickerRows".into(),
                    item_key: "path".into(),
                    title_field: "title".into(),
                    subtitle_field: Some("subtitle".into()),
                    subtitle_prefix: None,
                    subtitle_monospace: true,
                    badge_field: Some("badge".into()),
                    tag_field: None,
                    meta_field: Some("meta".into()),
                    enabled_field: Some("selected".into()),
                    toggle_action: Some(
                        UiActionSpec::remote("toggle_device")
                            .with_from_row("path", "path")
                            .with_send_keys(["selectedDevices", "viewJson"]),
                    ),
                    row_action: None,
                    menu_actions: vec![],
                    empty_text: Some(pick_zh_tw(lang, "No free devices available", "无可用空闲设备", "無可用空閒裝置").into()),
                    empty_icon: Some("storage".into()),
                },
            ],
        ),
        submit_label: Some(pick_zh_tw(lang, "Continue", "继续", "繼續").into()),
        submit_action: Some(
            UiActionSpec::remote("prepare_confirm")
                .with_arg("op", "pool_vdev")
                .with_send_keys([
                    "pickMode",
                    "activePool",
                    "formName",
                    "formLayout",
                    "selectedDevices",
                ]),
        ),
        destructive: true,
    };

    let pick_device_sheet = UiSheetSpec {
        title: "{{pickTitle}}".into(),
        body: UiNode::column(
            10.0,
            vec![UiNode::ItemList {
                id: "pick_single_device".into(),
                items_key: "pickerRows".into(),
                item_key: "path".into(),
                title_field: "title".into(),
                subtitle_field: Some("subtitle".into()),
                subtitle_prefix: None,
                subtitle_monospace: true,
                badge_field: Some("badge".into()),
                tag_field: None,
                meta_field: Some("meta".into()),
                enabled_field: None,
                toggle_action: None,
                row_action: Some(
                    UiActionSpec::remote("prepare_confirm")
                        .with_arg("op", "picked_device")
                        .with_from_row("device", "path")
                        .with_send_keys(["pickMode", "activeArray", "activePool", "activeVdev"]),
                ),
                menu_actions: vec![],
                empty_text: Some(pick_zh_tw(lang, "No free devices available", "无可用空闲设备", "無可用空閒裝置").into()),
                empty_icon: Some("storage".into()),
            }],
        ),
        submit_label: None,
        submit_action: None,
        destructive: false,
    };

    let confirm_action_sheet = UiSheetSpec {
        title: pick_zh_tw(lang, "Confirm storage change", "确认存储变更", "確認儲存變更").into(),
        body: UiNode::column(
            10.0,
            vec![
                UiNode::Banner {
                    icon: Some("warning".into()),
                    label: pick_zh_tw(lang, "DESTRUCTIVE", "危险操作", "危險操作").into(),
                    title: String::new(),
                    title_key: Some("confirmTitle".into()),
                    trailing: None,
                    trailing_key: None,
                    monospace: false,
                    tone: Some(UiTone::Danger),
                    action: None,
                },
                UiNode::Text {
                    text: String::new(),
                    text_key: Some("confirmDetail".into()),
                    style: Some("body".into()),
                    monospace: true,
                    tone: None,
                },
                UiNode::KvRow {
                    label: pick_zh_tw(lang, "Type to confirm", "输入以确认", "輸入以確認").into(),
                    value: String::new(),
                    value_key: Some("confirmExpected".into()),
                    monospace: true,
                },
                UiNode::Input {
                    id: "confirm_word_input".into(),
                    label: Some(pick_zh_tw(lang, "Confirmation", "确认文本", "確認文字").into()),
                    placeholder: Some(pick_zh_tw(lang, "Type exact target shown above", "输入上方所示目标", "輸入上方所示目標").into()),
                    value: String::new(),
                    bind: Some("confirmInput".into()),
                    obscure: false,
                },
            ],
        ),
        submit_label: Some(pick_zh_tw(lang, "Execute", "执行", "執行").into()),
        submit_action: Some(
            UiActionSpec::remote("execute_confirmed").with_send_keys([
                "confirmActionJson",
                "confirmExpected",
                "confirmInput",
                "secretPass",
            ]),
        ),
        destructive: true,
    };

    let schedule_sheet = UiSheetSpec {
        title: "{{detailTitle}}".into(),
        body: UiNode::column(
            10.0,
            vec![
                UiNode::Select {
                    id: "schedule_every".into(),
                    label: Some(pick_zh_tw(lang, "Cadence", "频率", "頻率").into()),
                    value: "off".into(),
                    bind: Some("formLayout".into()),
                    options: vec![
                        UiOption::new("off", pick_zh_tw(lang, "Off", "关闭", "關閉")),
                        UiOption::new("weekly", pick_zh_tw(lang, "Weekly", "每周", "每週")),
                        UiOption::new("monthly", pick_zh_tw(lang, "Monthly", "每月", "每月")),
                    ],
                    action: None,
                },
                UiNode::Cond {
                    key: "formLayout".into(),
                    equals: Some(json!("weekly")),
                    truthy: None,
                    then: vec![UiNode::Select {
                        id: "schedule_weekday".into(),
                        label: Some(pick_zh_tw(lang, "Day of week", "星期", "星期").into()),
                        value: "6".into(),
                        bind: Some("formatLabel".into()),
                        options: vec![
                            UiOption::new("0", pick_zh_tw(lang, "Monday", "周一", "週一")),
                            UiOption::new("1", pick_zh_tw(lang, "Tuesday", "周二", "週二")),
                            UiOption::new("2", pick_zh_tw(lang, "Wednesday", "周三", "週三")),
                            UiOption::new("3", pick_zh_tw(lang, "Thursday", "周四", "週四")),
                            UiOption::new("4", pick_zh_tw(lang, "Friday", "周五", "週五")),
                            UiOption::new("5", pick_zh_tw(lang, "Saturday", "周六", "週六")),
                            UiOption::new("6", pick_zh_tw(lang, "Sunday", "周日", "週日")),
                        ],
                        action: None,
                    }],
                    otherwise: vec![],
                },
                UiNode::Cond {
                    key: "formLayout".into(),
                    equals: Some(json!("monthly")),
                    truthy: None,
                    then: vec![UiNode::Input {
                        id: "schedule_monthday".into(),
                        label: Some(pick_zh_tw(lang, "Day of month (1-28)", "日期 (1-28)", "日期 (1-28)").into()),
                        placeholder: Some("1".into()),
                        value: "1".into(),
                        bind: Some("mountPoint".into()),
                        obscure: false,
                    }],
                    otherwise: vec![],
                },
                UiNode::Cond {
                    key: "formLayout".into(),
                    equals: Some(json!("off")),
                    truthy: None,
                    then: vec![],
                    otherwise: vec![UiNode::Input {
                        id: "schedule_at".into(),
                        label: Some(pick_zh_tw(lang, "Time (HH:MM)", "时间 (HH:MM)", "時間 (HH:MM)").into()),
                        placeholder: Some("03:00".into()),
                        value: "03:00".into(),
                        bind: Some("formName".into()),
                        obscure: false,
                    }],
                },
            ],
        ),
        submit_label: Some(pick_zh_tw(lang, "Save", "保存", "儲存").into()),
        submit_action: Some(
            UiActionSpec::remote("save_schedule").with_send_keys([
                "activeDevice",
                "formLayout",
                "formName",
                "formatLabel",
                "mountPoint",
            ]),
        ),
        destructive: false,
    };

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
        .state("selectedSummary", json!(pick_zh_tw(lang, "0 selected", "已选 0 项", "已選 0 項")))
        .state("pickerRows", json!([]))
        .state("confirmTitle", json!(""))
        .state("confirmDetail", json!(""))
        .state("confirmExpected", json!(""))
        .state("confirmInput", json!(""))
        .state("confirmActionJson", json!(""))
        .derived(UiDerived {
            id: "filteredDisks".into(),
            source: "disks".into(),
            ops: vec![UiDerivedOp::Search {
                query_key: "query".into(),
                fields: vec![
                    "title".into(),
                    "subtitle".into(),
                    "path".into(),
                    "healthBadge".into(),
                ],
            }],
        })
        .derived(UiDerived {
            id: "filteredDiskCount".into(),
            source: "filteredDisks".into(),
            ops: vec![UiDerivedOp::Count],
        })
        .derived(UiDerived {
            id: "filteredVolumes".into(),
            source: "volumes".into(),
            ops: vec![
                UiDerivedOp::FilterEq {
                    field: "filterGroup".into(),
                    value: None,
                    value_key: Some("volumeFilter".into()),
                    ignore_values: vec!["all".into()],
                },
                UiDerivedOp::Search {
                    query_key: "query".into(),
                    fields: vec![
                        "title".into(),
                        "subtitle".into(),
                        "path".into(),
                        "badge".into(),
                    ],
                },
            ],
        })
        .derived(UiDerived {
            id: "filteredVolumeCount".into(),
            source: "filteredVolumes".into(),
            ops: vec![UiDerivedOp::Count],
        })
        .derived(UiDerived {
            id: "raidCount".into(),
            source: "raidArrays".into(),
            ops: vec![UiDerivedOp::Count],
        })
        .derived(UiDerived {
            id: "poolCount".into(),
            source: "zfsPools".into(),
            ops: vec![UiDerivedOp::Count],
        })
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
        .header_action(UiHeaderAction {
            id: "refresh".into(),
            label: pick_zh_tw(lang, "Refresh", "刷新", "重新整理").into(),
            icon: "refresh".into(),
            action: UiActionSpec::remote("load"),
        })
        .init_action("load")
        .refresh_action("load")
}

// -----------------------------------------------------------------------------
// Pure state-building & row projection helpers (fully unit-tested)
// -----------------------------------------------------------------------------

fn smart_badge(h: Option<&DiskHealth>, lang: Lang) -> String {
    match h {
        None => String::new(),
        Some(h) => match h.verdict {
            HealthVerdict::Healthy => match h.temperature {
                Some(t) => match lang {
                    Lang::Zh | Lang::ZhTw => format!("健康 · {:.0}°C", t),
                    _ => format!("Healthy · {:.0}°C", t),
                },
                None => pick_zh_tw(lang, "Healthy", "健康", "健康").into(),
            },
            HealthVerdict::Wearing => {
                let bad = h.bad_sectors.unwrap_or(0);
                match lang {
                    Lang::Zh => format!("损耗 ({bad} 坏块)"),
                    Lang::ZhTw => format!("損耗 ({bad} 壞塊)"),
                    _ => format!("Wearing ({bad} bad)"),
                }
            }
            HealthVerdict::Failing => pick_zh_tw(lang, "Failing", "故障", "故障").into(),
            HealthVerdict::Asleep => pick_zh_tw(lang, "Standby", "待机", "待機").into(),
            HealthVerdict::Unsupported => pick_zh_tw(lang, "No SMART", "无 SMART", "無 SMART").into(),
        },
    }
}

fn disk_rows(view: &StorageView, health_map: &HashMap<&str, &DiskHealth>, lang: Lang) -> Vec<Value> {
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
            sub_parts.push(pick_zh_tw(lang, "Removable", "可移除", "可移除").into());
        }
        let tag = if let Some(why) = view.busy.get(&disk.path) {
            busy_reason_label(why).to_string()
        } else {
            pick_zh_tw(lang, "Free", "空闲", "空閒").into()
        };
        let meta = match h {
            Some(h) if h.testing.is_some() => {
                let left = h.testing.unwrap_or(0);
                match lang {
                    Lang::Zh => format!("SMART 检测剩余 {left}%"),
                    Lang::ZhTw => format!("SMART 檢測剩餘 {left}%"),
                    _ => format!("SMART test {left}% left"),
                }
            }
            Some(h) if h.power_on_hours.is_some() => {
                format!("{}h", h.power_on_hours.unwrap_or(0))
            }
            _ => {
                let n = disk.children.len();
                match lang {
                    Lang::Zh => format!("{n} 分区"),
                    Lang::ZhTw => format!("{n} 分割區"),
                    _ => format!("{n} parts"),
                }
            }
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
                pick_zh_tw(lang, "System", "系统", "系統")
            } else if dev.is_luks() {
                if dev.is_luks_open() {
                    pick_zh_tw(lang, "LUKS Open", "LUKS 已解锁", "LUKS 已解鎖")
                } else {
                    pick_zh_tw(lang, "LUKS Locked", "LUKS 已锁定", "LUKS 已鎖定")
                }
            } else if is_grow {
                pick_zh_tw(lang, "Growable", "可扩展", "可擴展")
            } else if dev.mounted {
                pick_zh_tw(lang, "Mounted", "已挂载", "已掛載")
            } else if dev.mountable {
                pick_zh_tw(lang, "Mountable", "可挂载", "可掛載")
            } else if free_set.contains(dev.path.as_str()) {
                pick_zh_tw(lang, "Free", "空闲", "空閒")
            } else if let Some(why) = view.busy.get(&dev.path) {
                busy_reason_label(why)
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
                (Some(used), Some(avail)) => match lang {
                    Lang::Zh => format!("已用 {} · 可用 {}", format_bytes(used), format_bytes(avail)),
                    Lang::ZhTw => format!("已用 {} · 可用 {}", format_bytes(used), format_bytes(avail)),
                    _ => format!("{} used · {} free", format_bytes(used), format_bytes(avail)),
                },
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
    arrays
        .iter()
        .take(MAX_ITEMS_IN_UI)
        .map(|a| {
            let counts = match (a.working_disks, a.raid_disks) {
                (Some(w), Some(n)) => match lang {
                    Lang::Zh => format!("{w}/{n} 正常"),
                    Lang::ZhTw => format!("{w}/{n} 正常"),
                    _ => format!("{w}/{n} working"),
                },
                _ => {
                    let n = a.members.len();
                    match lang {
                        Lang::Zh => format!("{n} 成员"),
                        Lang::ZhTw => format!("{n} 成員"),
                        _ => format!("{n} members"),
                    }
                }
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
                pick_zh_tw(lang, "Degraded", "降级", "降級").into()
            } else {
                a.state.clone()
            };
            let meta = if a.growable {
                pick_zh_tw(lang, "Growable", "可扩展", "可擴展")
            } else {
                ""
            };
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
    pools
        .iter()
        .take(MAX_ITEMS_IN_UI)
        .map(|p| {
            let subtitle = match lang {
                Lang::Zh => format!(
                    "{} / {} (可用 {})",
                    format_bytes(p.allocated),
                    format_bytes(p.size),
                    format_bytes(p.free)
                ),
                Lang::ZhTw => format!(
                    "{} / {} (可用 {})",
                    format_bytes(p.allocated),
                    format_bytes(p.size),
                    format_bytes(p.free)
                ),
                _ => format!(
                    "{} / {} ({} free)",
                    format_bytes(p.allocated),
                    format_bytes(p.size),
                    format_bytes(p.free)
                ),
            };
            let meta = if p.scanning {
                pick_zh_tw(lang, "Scanning...", "扫描中...", "掃描中...").into()
            } else {
                format!("{} vdevs", p.vdevs.len())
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
        let total = degraded_raids + degraded_pools;
        match lang {
            Lang::Zh => format!("{total} 降级"),
            Lang::ZhTw => format!("{total} 降級"),
            _ => format!("{total} degraded"),
        }
    } else if smart_issues > 0 {
        match lang {
            Lang::Zh => format!("{smart_issues} SMART 告警"),
            Lang::ZhTw => format!("{smart_issues} SMART 警告"),
            _ => format!("{smart_issues} SMART warn"),
        }
    } else {
        pick_zh_tw(lang, "Healthy", "健康", "健康").into()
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
            activities.push(match lang {
                Lang::Zh => format!("zpool {} 扫描中", p.name),
                Lang::ZhTw => format!("zpool {} 掃描中", p.name),
                _ => format!("zpool {} scanning", p.name),
            });
        }
    }
    for h in &health.disks {
        if let Some(left) = h.testing {
            activities.push(match lang {
                Lang::Zh => format!("{} SMART 检测剩余 {left}%", h.device),
                Lang::ZhTw => format!("{} SMART 檢測剩餘 {left}%", h.device),
                _ => format!("{} SMART test {left}% left", h.device),
            });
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

    let free_count_text = match lang {
        Lang::Zh => format!("{} 空闲", view.free.len()),
        Lang::ZhTw => format!("{} 空閒", view.free.len()),
        _ => format!("{} free", view.free.len()),
    };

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
                sub.push(match lang {
                    Lang::Zh => format!("已有 {fs}"),
                    Lang::ZhTw => format!("已有 {fs}"),
                    _ => format!("existing {fs}"),
                });
            }
            let badge = if is_blocked {
                pick_zh_tw(lang, "Overlaps selection", "与已选重叠", "與已選重疊")
            } else if is_sel {
                pick_zh_tw(lang, "Selected", "已选", "已選")
            } else {
                pick_zh_tw(lang, "Free", "空闲", "空閒")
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
    let task_id = str_field(payload, "taskId");
    let Some(task) = Maintenance::from_id(task_id) else {
        return UiActionResult::new().toast(
            UiTone::Warning,
            pick_zh_tw(lang, "Unknown maintenance task", "未知维护任务", "未知維護工作"),
        );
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
        "detailTitle": task.label(),
        "formLayout": every,
        "formName": at_time,
        "formatLabel": weekday,
        "mountPoint": monthday,
    }))
    .effect(UiEffect::OpenSheet {
        sheet: "schedule_sheet".into(),
    })
}

/// Tuple describing one host-stored maintenance schedule row:
/// `(id, every, at_time, day, last_run, last_error)`.
pub type ConfiguredSchedule = (String, String, String, u8, Option<String>, Option<String>);

/// Projects host-stored schedule rows onto the fixed set of storage
/// maintenance tasks for UI rendering.
pub fn build_maintenance_rows(configured: &[ConfiguredSchedule], lang: Lang) -> Vec<Value> {
    Maintenance::ALL
        .iter()
        .map(|task| {
            let found = configured.iter().find(|(id, ..)| id == task.id());
            let (every, at_time, day, badge, subtitle, meta) = match found {
                Some((_, every, at_time, day, last_run, last_error)) => {
                    let summary = format_schedule_summary(every, *day, at_time);
                    let meta = match (last_error.as_deref(), last_run.as_deref()) {
                        (Some("sudoNeedsPassword"), _) => pick_zh_tw(
                            lang,
                            "Needs NOPASSWD sudo",
                            "需要 NOPASSWD sudo",
                            "需要 NOPASSWD sudo",
                        )
                        .to_string(),
                        (Some(err), _) => {
                            let trunc = truncate_utf8(err, 80);
                            match lang {
                                Lang::Zh => format!("错误: {trunc}"),
                                Lang::ZhTw => format!("錯誤: {trunc}"),
                                _ => format!("Error: {trunc}"),
                            }
                        }
                        (None, Some(ts)) => {
                            let short = ts.get(..16).unwrap_or(ts);
                            match lang {
                                Lang::Zh => format!("上次运行: {short}"),
                                Lang::ZhTw => format!("上次執行: {short}"),
                                _ => format!("Last run: {short}"),
                            }
                        }
                        (None, None) => {
                            pick_zh_tw(lang, "Never run", "从未运行", "從未執行").to_string()
                        }
                    };
                    (
                        every.clone(),
                        at_time.clone(),
                        day.to_string(),
                        if last_error.is_some() {
                            pick_zh_tw(lang, "Failed", "失败", "失敗")
                        } else {
                            pick_zh_tw(lang, "Scheduled", "已计划", "已排程")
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
                    pick_zh_tw(lang, "Off", "关闭", "關閉").to_string(),
                    pick_zh_tw(lang, "Off", "关闭", "關閉").to_string(),
                    String::new(),
                ),
            };
            json!({
                "id": task.id(),
                "title": task.label(),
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
    let path = str_field(payload, "path");
    let Some(view) = parse_cached_view(payload) else {
        return UiActionResult::new().toast(
            UiTone::Warning,
            pick_zh_tw(lang, "Refresh storage state first", "请先刷新存储状态", "請先重新整理儲存狀態"),
        );
    };
    let Some(disk) = model::find(&view.disks, path) else {
        return UiActionResult::new().toast(
            UiTone::Warning,
            match lang {
                Lang::Zh => format!("未找到磁盘 {path}"),
                Lang::ZhTw => format!("找不到磁碟 {path}"),
                _ => format!("Disk {path} not found"),
            },
        );
    };
    let health_list = parse_cached_health(payload);
    let h = health_list.iter().find(|d| d.device == path);

    let mut lines = vec![
        format!("{}: {}", pick_zh_tw(lang, "Path", "路径", "路徑"), disk.path),
        format!("{}: {}", pick_zh_tw(lang, "Size", "容量", "容量"), format_bytes(disk.size)),
    ];
    if let Some(m) = &disk.model {
        lines.push(format!("{}: {m}", pick_zh_tw(lang, "Model", "型号", "型號")));
    }
    if let Some(s) = &disk.serial {
        lines.push(format!("{}: {s}", pick_zh_tw(lang, "Serial", "序列号", "序號")));
    }
    if let Some(t) = &disk.transport {
        lines.push(format!(
            "{}: {} ({})",
            pick_zh_tw(lang, "Interface", "接口", "介面"),
            t.to_ascii_uppercase(),
            if disk.rotational { "HDD" } else { "SSD" }
        ));
    }
    if let Some(why) = view.busy.get(&disk.path) {
        lines.push(format!("{}: {}", pick_zh_tw(lang, "Status", "状态", "狀態"), busy_reason_label(why)));
    } else {
        lines.push(format!(
            "{}: {}",
            pick_zh_tw(lang, "Status", "状态", "狀態"),
            pick_zh_tw(lang, "Free", "空闲", "空閒")
        ));
    }
    if let Some(h) = h {
        lines.push(format!("SMART: {}", smart_badge(Some(h), lang)));
        if let Some(hrs) = h.power_on_hours {
            lines.push(format!("{}: {hrs}h", pick_zh_tw(lang, "Power-on hours", "通电时间", "通電時間")));
        }
        if let Some(bad) = h.bad_sectors {
            lines.push(format!(
                "{}: {bad}",
                pick_zh_tw(lang, "Bad sectors / media errors", "坏扇区 / 介质错误", "壞軌 / 媒體錯誤")
            ));
        }
        if let Some(left) = h.testing {
            lines.push(match lang {
                Lang::Zh => format!("自检进行中: 剩余 {left}%"),
                Lang::ZhTw => format!("自檢進行中: 剩餘 {left}%"),
                _ => format!("Self-test running: {left}% remaining"),
            });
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
                .map(|t| {
                    let kind = if t.long {
                        pick_zh_tw(lang, "Long", "完整", "完整")
                    } else {
                        pick_zh_tw(lang, "Short", "快速", "快速")
                    };
                    match t.hours {
                        Some(hrs) => format!("{kind}: {} @ {hrs}h", t.outcome),
                        None => format!("{kind}: {}", t.outcome),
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
    .effect(UiEffect::OpenSheet {
        sheet: "disk_detail".into(),
    })
}

pub fn handle_open_volume(payload: &Value, lang: Lang) -> UiActionResult {
    let path = str_field(payload, "path");
    let Some(view) = parse_cached_view(payload) else {
        return UiActionResult::new().toast(
            UiTone::Warning,
            pick_zh_tw(lang, "Refresh storage state first", "请先刷新存储状态", "請先重新整理儲存狀態"),
        );
    };
    let Some(dev) = model::find(&view.disks, path) else {
        return UiActionResult::new().toast(
            UiTone::Warning,
            match lang {
                Lang::Zh => format!("未找到卷 {path}"),
                Lang::ZhTw => format!("找不到卷 {path}"),
                _ => format!("Volume {path} not found"),
            },
        );
    };

    let mut lines = vec![
        format!("{}: {}", pick_zh_tw(lang, "Path", "路径", "路徑"), dev.path),
        format!(
            "{}: {} · {}: {}",
            pick_zh_tw(lang, "Type", "类型", "類型"),
            dev.kind,
            pick_zh_tw(lang, "Size", "容量", "容量"),
            format_bytes(dev.size)
        ),
    ];
    if let Some(fs) = &dev.fstype {
        lines.push(format!("{}: {fs}", pick_zh_tw(lang, "Filesystem", "文件系统", "檔案系統")));
    }
    if let Some(label) = &dev.label {
        lines.push(format!("{}: {label}", pick_zh_tw(lang, "Label", "卷标", "標籤")));
    }
    if let Some(uuid) = &dev.uuid {
        lines.push(format!("UUID: {uuid}"));
    }
    if !dev.mountpoints.is_empty() {
        lines.push(format!(
            "{}: {}",
            pick_zh_tw(lang, "Mountpoints", "挂载点", "掛載點"),
            dev.mountpoints.join(", ")
        ));
    }
    if let (Some(used), Some(avail)) = (dev.used, dev.available) {
        lines.push(match lang {
            Lang::Zh | Lang::ZhTw => format!(
                "用量: 已用 {} / 可用 {}",
                format_bytes(used),
                format_bytes(avail)
            ),
            _ => format!(
                "Usage: {} used / {} free",
                format_bytes(used),
                format_bytes(avail)
            ),
        });
    }
    if let Some(why) = view.busy.get(&dev.path) {
        lines.push(format!("{}: {}", pick_zh_tw(lang, "State", "状态", "狀態"), busy_reason_label(why)));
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
    .effect(UiEffect::OpenSheet {
        sheet: "volume_detail".into(),
    })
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
    .effect(UiEffect::CloseSheet)
    .effect(UiEffect::OpenSheet {
        sheet: "mount_sheet".into(),
    })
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
    .effect(UiEffect::CloseSheet)
    .effect(UiEffect::OpenSheet {
        sheet: "format_sheet".into(),
    })
}

pub fn handle_open_unlock(payload: &Value) -> UiActionResult {
    let device = str_field(payload, "activeDevice");
    patch_from(json!({
        "activeDevice": device,
        "secretPass": "",
    }))
    .effect(UiEffect::CloseSheet)
    .effect(UiEffect::OpenSheet {
        sheet: "unlock_sheet".into(),
    })
}

pub fn handle_open_raid(payload: &Value, lang: Lang) -> UiActionResult {
    let name = str_field(payload, "name");
    let Some(view) = parse_cached_view(payload) else {
        return UiActionResult::new().toast(
            UiTone::Warning,
            pick_zh_tw(lang, "Refresh storage state first", "请先刷新存储状态", "請先重新整理儲存狀態"),
        );
    };
    let Some(array) = view.arrays.iter().find(|a| a.name == name) else {
        return UiActionResult::new().toast(
            UiTone::Warning,
            match lang {
                Lang::Zh => format!("未找到阵列 /dev/{name}"),
                Lang::ZhTw => format!("找不到陣列 /dev/{name}"),
                _ => format!("Array /dev/{name} not found"),
            },
        );
    };

    let mut lines = vec![
        format!("{}: /dev/{}", pick_zh_tw(lang, "Array", "阵列", "陣列"), array.name),
        format!(
            "{}: {} · {}: {}",
            pick_zh_tw(lang, "Level", "级别", "等級"),
            array.level.as_deref().unwrap_or("inactive"),
            pick_zh_tw(lang, "State", "状态", "狀態"),
            array.state
        ),
    ];
    if let (Some(w), Some(n)) = (array.working_disks, array.raid_disks) {
        lines.push(match lang {
            Lang::Zh => format!("磁盘: {w}/{n} 正常"),
            Lang::ZhTw => format!("磁碟: {w}/{n} 正常"),
            _ => format!("Disks: {w}/{n} working"),
        });
    }
    if let Some(s) = &array.sync {
        let pct = format!("{:.1}%", s.permille as f64 / 10.0);
        let sync_lbl = pick_zh_tw(lang, "Sync", "同步", "同步");
        lines.push(match &s.finish {
            Some(eta) => format!("{sync_lbl}: {} {pct} (ETA {eta})", s.action),
            None => format!("{sync_lbl}: {} {pct}", s.action),
        });
    }
    if let Some(dev) = model::find(&view.disks, &format!("/dev/{}", array.name)) {
        lines.push(format!("{}: {}", pick_zh_tw(lang, "Size", "容量", "容量"), format_bytes(dev.size)));
        if let Some(fs) = &dev.fstype {
            lines.push(format!("{}: {fs}", pick_zh_tw(lang, "Filesystem", "文件系统", "檔案系統")));
        }
        if let Some(mp) = dev.primary_mountpoint() {
            lines.push(format!("{}: {mp}", pick_zh_tw(lang, "Mounted at", "挂载于", "掛載於")));
        }
    }

    let member_rows: Vec<Value> = array
        .members
        .iter()
        .map(|m| {
            let path = format!("/dev/{}", m.name);
            let badge = if m.faulty {
                pick_zh_tw(lang, "Faulty", "故障", "故障")
            } else if m.spare {
                pick_zh_tw(lang, "Spare", "热备", "備援")
            } else {
                pick_zh_tw(lang, "Working", "正常", "正常")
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
    .effect(UiEffect::OpenSheet {
        sheet: "raid_detail".into(),
    })
}

pub fn handle_open_create_raid(payload: &Value, lang: Lang) -> UiActionResult {
    let Some(view) = parse_cached_view(payload) else {
        return UiActionResult::new().toast(
            UiTone::Warning,
            pick_zh_tw(lang, "Refresh storage state first", "请先刷新存储状态", "請先重新整理儲存狀態"),
        );
    };
    let rows = free_picker_rows(&view, &[], lang);
    patch_from(json!({
        "formName": view.next_md,
        "formLayout": "1",
        "selectedDevices": [],
        "selectedSummary": pick_zh_tw(lang, "0 selected", "已选 0 项", "已選 0 項"),
        "pickerRows": rows,
    }))
    .effect(UiEffect::OpenSheet {
        sheet: "create_raid_sheet".into(),
    })
}

pub fn handle_open_pool(payload: &Value, lang: Lang) -> UiActionResult {
    let name = str_field(payload, "name");
    let Some(view) = parse_cached_view(payload) else {
        return UiActionResult::new().toast(
            UiTone::Warning,
            pick_zh_tw(lang, "Refresh storage state first", "请先刷新存储状态", "請先重新整理儲存狀態"),
        );
    };
    let Some(pool) = view.pools.iter().find(|p| p.name == name) else {
        return UiActionResult::new().toast(
            UiTone::Warning,
            match lang {
                Lang::Zh => format!("未找到存储池 {name}"),
                Lang::ZhTw => format!("找不到儲存池 {name}"),
                _ => format!("Pool {name} not found"),
            },
        );
    };

    let mut lines = vec![
        format!("{}: {} ({})", pick_zh_tw(lang, "Pool", "存储池", "儲存池"), pool.name, pool.health),
        match lang {
            Lang::Zh | Lang::ZhTw => format!(
                "容量: 已用 {} / 共 {} (可用 {})",
                format_bytes(pool.allocated),
                format_bytes(pool.size),
                format_bytes(pool.free)
            ),
            _ => format!(
                "Capacity: {} used / {} total ({} free)",
                format_bytes(pool.allocated),
                format_bytes(pool.size),
                format_bytes(pool.free)
            ),
        },
    ];
    if let Some(scan) = &pool.scan {
        lines.push(format!("{}: {scan}", pick_zh_tw(lang, "Scan", "扫描", "掃描")));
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
                sub_parts.push(match lang {
                    Lang::Zh => format!("{} 错误", v.errors),
                    Lang::ZhTw => format!("{} 錯誤", v.errors),
                    _ => format!("{} errors", v.errors),
                });
            }
            let act_hint = [
                v.actions.replace.then_some(pick_zh_tw(lang, "replace", "替换", "取代")),
                v.actions.attach.then_some(pick_zh_tw(lang, "attach", "附加", "附加")),
                v.actions.remove.then_some(pick_zh_tw(lang, "remove", "移除", "移除")),
                v.actions.online.then_some(pick_zh_tw(lang, "online", "上线", "上線")),
            ]
            .into_iter()
            .flatten()
            .collect::<Vec<_>>()
            .join(", ");
            let summary = format!(
                "{}: {}\nVdev: {}\n{}: {}\n{}: {}{}",
                pick_zh_tw(lang, "Pool", "存储池", "儲存池"),
                pool.name,
                v.name,
                pick_zh_tw(lang, "State", "状态", "狀態"),
                v.state,
                pick_zh_tw(lang, "Errors", "错误", "錯誤"),
                v.errors,
                v.section
                    .as_deref()
                    .map(|s| format!("\n{}: {s}", pick_zh_tw(lang, "Section", "分段", "區段")))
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
    .effect(UiEffect::OpenSheet {
        sheet: "pool_detail".into(),
    })
}

pub fn handle_open_vdev(payload: &Value, lang: Lang) -> UiActionResult {
    let vdev = str_field(payload, "vdev");
    let can_replace = bool_field(payload, "canReplace");
    let can_attach = bool_field(payload, "canAttach");
    let can_remove = bool_field(payload, "canRemove");
    let can_online = bool_field(payload, "canOnline");
    if !(can_replace || can_attach || can_remove || can_online) {
        return UiActionResult::new().toast(
            UiTone::Neutral,
            match lang {
                Lang::Zh => format!("{vdev} 无可用直接操作"),
                Lang::ZhTw => format!("{vdev} 無可用直接操作"),
                _ => format!("No direct device actions for {vdev}"),
            },
        );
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
    .effect(UiEffect::CloseSheet)
    .effect(UiEffect::OpenSheet {
        sheet: "vdev_detail".into(),
    })
}

pub fn handle_open_pool_form(payload: &Value, lang: Lang) -> UiActionResult {
    let mode = str_field(payload, "mode");
    let from_sheet = bool_field(payload, "fromSheet");
    let Some(view) = parse_cached_view(payload) else {
        return UiActionResult::new().toast(
            UiTone::Warning,
            pick_zh_tw(lang, "Refresh storage state first", "请先刷新存储状态", "請先重新整理儲存狀態"),
        );
    };
    let title = if mode == "add_vdev" {
        let pool = str_field(payload, "activePool");
        match lang {
            Lang::Zh => format!("向 {pool} 添加 vdev"),
            Lang::ZhTw => format!("向 {pool} 新增 vdev"),
            _ => format!("Add vdev to {pool}"),
        }
    } else {
        pick_zh_tw(lang, "Create ZFS Pool", "创建 ZFS 存储池", "建立 ZFS 儲存池").into()
    };
    let rows = free_picker_rows(&view, &[], lang);
    let mut res = patch_from(json!({
        "pickMode": mode,
        "pickTitle": title,
        "formName": "",
        "formLayout": "mirror",
        "selectedDevices": [],
        "selectedSummary": pick_zh_tw(lang, "0 selected", "已选 0 项", "已選 0 項"),
        "pickerRows": rows,
    }));
    if from_sheet {
        res = res.effect(UiEffect::CloseSheet);
    }
    res.effect(UiEffect::OpenSheet {
        sheet: "pool_vdev_sheet".into(),
    })
}

pub fn handle_open_pick_device(payload: &Value, lang: Lang) -> UiActionResult {
    let mode = str_field(payload, "mode");
    let Some(view) = parse_cached_view(payload) else {
        return UiActionResult::new().toast(
            UiTone::Warning,
            pick_zh_tw(lang, "Refresh storage state first", "请先刷新存储状态", "請先重新整理儲存狀態"),
        );
    };
    let arr = str_field(payload, "activeArray");
    let pool = str_field(payload, "activePool");
    let vdev = str_field(payload, "activeVdev");
    let title = match mode {
        "add_to_raid" => match lang {
            Lang::Zh => format!("向 /dev/{arr} 添加设备"),
            Lang::ZhTw => format!("向 /dev/{arr} 新增裝置"),
            _ => format!("Add device to /dev/{arr}"),
        },
        "grow_raid" => match lang {
            Lang::Zh => format!("扩展 /dev/{arr}"),
            Lang::ZhTw => format!("擴展 /dev/{arr}"),
            _ => format!("Grow /dev/{arr}"),
        },
        "add_spare" => match lang {
            Lang::Zh => format!("向 {pool} 添加热备盘"),
            Lang::ZhTw => format!("向 {pool} 新增備援磁碟"),
            _ => format!("Add spare to {pool}"),
        },
        "replace_in_pool" => match lang {
            Lang::Zh => format!("在 {pool} 中替换 {vdev}"),
            Lang::ZhTw => format!("在 {pool} 中取代 {vdev}"),
            _ => format!("Replace {vdev} in {pool}"),
        },
        "attach_to_pool" => match lang {
            Lang::Zh => format!("在 {pool} 中为 {vdev} 附加镜像"),
            Lang::ZhTw => format!("在 {pool} 中為 {vdev} 附加鏡像"),
            _ => format!("Attach mirror to {vdev} in {pool}"),
        },
        _ => pick_zh_tw(lang, "Select device", "选择设备", "選擇裝置").into(),
    };
    let rows = free_picker_rows(&view, &[], lang);
    patch_from(json!({
        "pickMode": mode,
        "pickTitle": title,
        "pickerRows": rows,
    }))
    .effect(UiEffect::CloseSheet)
    .effect(UiEffect::OpenSheet {
        sheet: "pick_device_sheet".into(),
    })
}

pub fn handle_toggle_device(payload: &Value, lang: Lang) -> UiActionResult {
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
            .toast(
                UiTone::Warning,
                match lang {
                    Lang::Zh => format!("{path} 与已选设备重叠"),
                    Lang::ZhTw => format!("{path} 與已選裝置重疊"),
                    _ => format!("{path} overlaps an already selected device"),
                },
            );
        }
        if !selected.contains(&path) {
            selected.push(path);
        }
    } else {
        selected.retain(|s| s != &path);
    }

    let summary = if selected.is_empty() {
        pick_zh_tw(lang, "0 selected", "已选 0 项", "已選 0 項").into()
    } else {
        let count = selected.len();
        let joined = selected.join(", ");
        match lang {
            Lang::Zh => format!("已选 {count} 项: {joined}"),
            Lang::ZhTw => format!("已選 {count} 項: {joined}"),
            _ => format!("{count} selected: {joined}"),
        }
    };
    let rows = free_picker_rows(&view, &selected, lang);
    patch_from(json!({
        "selectedDevices": selected,
        "selectedSummary": summary,
        "pickerRows": rows,
    }))
}

pub fn handle_prepare_confirm(payload: &Value, lang: Lang) -> UiActionResult {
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
            (
                StorageAction::Partition {
                    device: device.clone(),
                },
                match lang {
                    Lang::Zh => format!("将 {device} 初始化为 GPT 分区表"),
                    Lang::ZhTw => format!("將 {device} 初始化為 GPT 分割區表"),
                    _ => format!("Initialize {device} with a new GPT partition"),
                },
                match lang {
                    Lang::Zh => format!("{device} 上的所有分区和数据将被清除。"),
                    Lang::ZhTw => format!("{device} 上的所有分割區與資料將被清除。"),
                    _ => format!("All partitions and data on {device} will be wiped."),
                },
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
                    return UiActionResult::new()
                        .toast(UiTone::Danger, model::StorageError::InvalidPassphrase.message());
                }
                if p1 != p2 {
                    return UiActionResult::new().toast(
                        UiTone::Danger,
                        pick_zh_tw(
                            lang,
                            "LUKS passphrases do not match",
                            "两次输入的 LUKS 密码不一致",
                            "兩次輸入的 LUKS 密碼不一致",
                        ),
                    );
                }
            }
            let detail = format!(
                "{}: {device}\n{}: {fstype}{}{}",
                pick_zh_tw(lang, "Device", "设备", "裝置"),
                pick_zh_tw(lang, "Filesystem", "文件系统", "檔案系統"),
                label
                    .as_deref()
                    .map(|l| format!("\n{}: {l}", pick_zh_tw(lang, "Label", "卷标", "標籤")))
                    .unwrap_or_default(),
                if encrypt {
                    format!("\n{}: LUKS2", pick_zh_tw(lang, "Encryption", "加密", "加密"))
                } else {
                    String::new()
                }
            );
            (
                StorageAction::Format {
                    device: device.clone(),
                    fstype,
                    label,
                    encrypt,
                },
                match lang {
                    Lang::Zh => format!("格式化 {device}（清除所有数据）"),
                    Lang::ZhTw => format!("格式化 {device}（清除所有資料）"),
                    _ => format!("Format {device} (erases all data)"),
                },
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
                pick_zh_tw(lang, "Array", "阵列", "陣列"),
                pick_zh_tw(lang, "Level", "级别", "等級"),
                pick_zh_tw(lang, "Devices", "设备", "裝置"),
                devices.len(),
                devices.join(", ")
            );
            (
                StorageAction::CreateRaid {
                    name: name.clone(),
                    level,
                    devices,
                },
                match lang {
                    Lang::Zh => format!("创建 RAID {level} 阵列 /dev/{name}"),
                    Lang::ZhTw => format!("建立 RAID {level} 陣列 /dev/{name}"),
                    _ => format!("Create RAID {level} array /dev/{name}"),
                },
                detail,
                name,
                false,
            )
        }
        "delete_raid" => {
            let array = str_field(payload, "activeArray").to_string();
            (
                StorageAction::DeleteRaid {
                    array: array.clone(),
                },
                match lang {
                    Lang::Zh => format!("停止并删除 RAID 阵列 /dev/{array}"),
                    Lang::ZhTw => format!("停止並刪除 RAID 陣列 /dev/{array}"),
                    _ => format!("Stop and delete RAID array /dev/{array}"),
                },
                match lang {
                    Lang::Zh => format!("停止 /dev/{array}，清除成员超级块并从 mdadm.conf 移除。"),
                    Lang::ZhTw => format!("停止 /dev/{array}，清除成員超級區塊並從 mdadm.conf 移除。"),
                    _ => format!("Stops /dev/{array}, zeroes member superblocks, and removes it from mdadm.conf."),
                },
                array,
                false,
            )
        }
        "remove_from_raid" => {
            let array = str_field(payload, "activeArray").to_string();
            let device = str_field(payload, "device").to_string();
            let expected = device.rsplit('/').next().unwrap_or(&device).to_string();
            (
                StorageAction::RemoveFromRaid {
                    array: array.clone(),
                    device: device.clone(),
                },
                match lang {
                    Lang::Zh => format!("将 {device} 标记故障并从 /dev/{array} 移除"),
                    Lang::ZhTw => format!("將 {device} 標記故障並從 /dev/{array} 移除"),
                    _ => format!("Fail and remove {device} from /dev/{array}"),
                },
                match lang {
                    Lang::Zh => format!("将 {device} 标记为故障并从 /dev/{array} 移除。"),
                    Lang::ZhTw => format!("將 {device} 標記為故障並從 /dev/{array} 移除。"),
                    _ => format!("Marks {device} faulty and removes it from /dev/{array}."),
                },
                expected,
                false,
            )
        }
        "destroy_pool" => {
            let name = str_field(payload, "activePool").to_string();
            (
                StorageAction::DestroyPool { name: name.clone() },
                match lang {
                    Lang::Zh => format!("销毁 ZFS 存储池 {name}"),
                    Lang::ZhTw => format!("銷毀 ZFS 儲存池 {name}"),
                    _ => format!("Destroy ZFS pool {name}"),
                },
                match lang {
                    Lang::Zh => format!("永久销毁 ZFS 存储池 {name} 及其所有数据集。"),
                    Lang::ZhTw => format!("永久銷毀 ZFS 儲存池 {name} 及其所有資料集。"),
                    _ => format!("Permanently destroys ZFS pool {name} and all datasets in it."),
                },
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
                    pick_zh_tw(lang, "Pool", "存储池", "儲存池"),
                    pick_zh_tw(lang, "New vdev layout", "新 vdev 布局", "新 vdev 配置"),
                    pick_zh_tw(lang, "Devices", "设备", "裝置"),
                    devices.len(),
                    devices.join(", ")
                );
                (
                    StorageAction::AddToPool {
                        name: name.clone(),
                        layout,
                        devices,
                    },
                    match lang {
                        Lang::Zh => format!("向 ZFS 存储池 {name} 添加 vdev"),
                        Lang::ZhTw => format!("向 ZFS 儲存池 {name} 新增 vdev"),
                        _ => format!("Add vdev to ZFS pool {name}"),
                    },
                    detail,
                    name,
                    false,
                )
            } else {
                let name = str_field(payload, "formName").trim().to_string();
                let detail = format!(
                    "{}: {name}\n{}: {layout}\n{} ({}): {}",
                    pick_zh_tw(lang, "Pool", "存储池", "儲存池"),
                    pick_zh_tw(lang, "Layout", "布局", "配置"),
                    pick_zh_tw(lang, "Devices", "设备", "裝置"),
                    devices.len(),
                    devices.join(", ")
                );
                (
                    StorageAction::CreatePool {
                        name: name.clone(),
                        layout,
                        devices,
                    },
                    match lang {
                        Lang::Zh => format!("创建 ZFS 存储池 {name}"),
                        Lang::ZhTw => format!("建立 ZFS 儲存池 {name}"),
                        _ => format!("Create ZFS pool {name}"),
                    },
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
                    (
                        StorageAction::AddToRaid {
                            array: array.clone(),
                            device: device.clone(),
                        },
                        match lang {
                            Lang::Zh => format!("将 {device} 添加到 /dev/{array}"),
                            Lang::ZhTw => format!("將 {device} 新增至 /dev/{array}"),
                            _ => format!("Add {device} to /dev/{array}"),
                        },
                        match lang {
                            Lang::Zh => format!("清除 {device} 上的旧超级块并添加到 /dev/{array}。"),
                            Lang::ZhTw => format!("清除 {device} 上的舊超級區塊並新增至 /dev/{array}。"),
                            _ => format!("Zeroes any stale superblock on {device} and adds it to /dev/{array}."),
                        },
                        device,
                        false,
                    )
                }
                "grow_raid" => {
                    let array = str_field(payload, "activeArray").to_string();
                    (
                        StorageAction::GrowRaid {
                            array: array.clone(),
                            device: device.clone(),
                        },
                        match lang {
                            Lang::Zh => format!("使用 {device} 扩展 /dev/{array}"),
                            Lang::ZhTw => format!("使用 {device} 擴展 /dev/{array}"),
                            _ => format!("Grow /dev/{array} with {device}"),
                        },
                        match lang {
                            Lang::Zh => format!("添加 {device} 并增加 /dev/{array} 的 --raid-devices。"),
                            Lang::ZhTw => format!("新增 {device} 並增加 /dev/{array} 的 --raid-devices。"),
                            _ => format!("Adds {device} and increments --raid-devices on /dev/{array}."),
                        },
                        device,
                        false,
                    )
                }
                "add_spare" => {
                    let name = str_field(payload, "activePool").to_string();
                    (
                        StorageAction::AddSpare {
                            name: name.clone(),
                            devices: vec![device.clone()],
                        },
                        match lang {
                            Lang::Zh => format!("向 ZFS 存储池 {name} 添加热备盘 {device}"),
                            Lang::ZhTw => format!("向 ZFS 儲存池 {name} 新增備援磁碟 {device}"),
                            _ => format!("Add spare {device} to ZFS pool {name}"),
                        },
                        match lang {
                            Lang::Zh => format!("清除 {device} 并作为热备盘添加到存储池 {name}。"),
                            Lang::ZhTw => format!("清除 {device} 並作為備援磁碟新增至儲存池 {name}。"),
                            _ => format!("Wipes {device} and adds it as a hot spare to pool {name}."),
                        },
                        device,
                        false,
                    )
                }
                "replace_in_pool" => {
                    let name = str_field(payload, "activePool").to_string();
                    let old = str_field(payload, "activeVdev").to_string();
                    (
                        StorageAction::ReplaceInPool {
                            name: name.clone(),
                            old: old.clone(),
                            new: device.clone(),
                        },
                        match lang {
                            Lang::Zh => format!("在 {name} 中用 {device} 替换 {old}"),
                            Lang::ZhTw => format!("在 {name} 中用 {device} 取代 {old}"),
                            _ => format!("Replace {old} with {device} in {name}"),
                        },
                        match lang {
                            Lang::Zh => format!("清除 {device}，启用 autoexpand 并在存储池 {name} 中替换 {old}。"),
                            Lang::ZhTw => format!("清除 {device}，啟用 autoexpand 並在儲存池 {name} 中取代 {old}。"),
                            _ => format!("Wipes {device}, enables autoexpand, and replaces {old} in pool {name}."),
                        },
                        device,
                        false,
                    )
                }
                "attach_to_pool" => {
                    let name = str_field(payload, "activePool").to_string();
                    let existing = str_field(payload, "activeVdev").to_string();
                    (
                        StorageAction::AttachToPool {
                            name: name.clone(),
                            existing: existing.clone(),
                            new: device.clone(),
                        },
                        match lang {
                            Lang::Zh => format!("在 {name} 中将 {device} 附加为 {existing} 的镜像"),
                            Lang::ZhTw => format!("在 {name} 中將 {device} 附加為 {existing} 的鏡像"),
                            _ => format!("Attach {device} to {existing} in {name}"),
                        },
                        match lang {
                            Lang::Zh => format!("清除 {device} 并作为镜像附加到 {name} 中的 {existing}。"),
                            Lang::ZhTw => format!("清除 {device} 並作為鏡像附加至 {name} 中的 {existing}。"),
                            _ => format!("Wipes {device} and attaches it as a mirror side to {existing} in {name}."),
                        },
                        device,
                        false,
                    )
                }
                _ => {
                    return UiActionResult::new().toast(
                        UiTone::Danger,
                        pick_zh_tw(lang, "Unknown operation", "未知操作", "未知操作"),
                    );
                }
            }
        }
        _ => {
            return UiActionResult::new().toast(
                UiTone::Danger,
                pick_zh_tw(lang, "Unknown operation", "未知操作", "未知操作"),
            );
        }
    };

    if let Err(err) = action.validate() {
        return UiActionResult::new().toast(UiTone::Danger, err.message());
    }
    let Ok(action_json) = serde_json::to_string(&action) else {
        return UiActionResult::new().toast(
            UiTone::Danger,
            pick_zh_tw(lang, "Failed to encode action", "操作编码失败", "操作編碼失敗"),
        );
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
        .effect(UiEffect::CloseSheet)
        .effect(UiEffect::OpenSheet {
            sheet: "confirm_action".into(),
        })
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
    match action {
        StorageAction::Partition { device } => match lang {
            Lang::Zh => format!("已在 {device} 上初始化 GPT 分区"),
            Lang::ZhTw => format!("已在 {device} 上初始化 GPT 分割區"),
            _ => format!("Initialized GPT partition on {device}"),
        },
        StorageAction::Format { device, fstype, .. } => match lang {
            Lang::Zh => format!("已将 {device} 格式化为 {fstype}"),
            Lang::ZhTw => format!("已將 {device} 格式化為 {fstype}"),
            _ => format!("Formatted {device} as {fstype}"),
        },
        StorageAction::Mount {
            device, mountpoint, ..
        } => match lang {
            Lang::Zh => format!("已将 {device} 挂载到 {mountpoint}"),
            Lang::ZhTw => format!("已將 {device} 掛載到 {mountpoint}"),
            _ => format!("Mounted {device} at {mountpoint}"),
        },
        StorageAction::Unmount { mountpoint } => match lang {
            Lang::Zh => format!("已卸载 {mountpoint}"),
            Lang::ZhTw => format!("已卸載 {mountpoint}"),
            _ => format!("Unmounted {mountpoint}"),
        },
        StorageAction::CreateRaid { name, .. } => match lang {
            Lang::Zh => format!("已创建 RAID 阵列 /dev/{name}"),
            Lang::ZhTw => format!("已建立 RAID 陣列 /dev/{name}"),
            _ => format!("Created RAID array /dev/{name}"),
        },
        StorageAction::AddToRaid { array, device } => match lang {
            Lang::Zh => format!("已将 {device} 添加到 /dev/{array}"),
            Lang::ZhTw => format!("已將 {device} 新增至 /dev/{array}"),
            _ => format!("Added {device} to /dev/{array}"),
        },
        StorageAction::RemoveFromRaid { array, device } => match lang {
            Lang::Zh | Lang::ZhTw => format!("已从 /dev/{array} 移除 {device}"),
            _ => format!("Removed {device} from /dev/{array}"),
        },
        StorageAction::DeleteRaid { array } => match lang {
            Lang::Zh => format!("已删除 RAID 阵列 /dev/{array}"),
            Lang::ZhTw => format!("已刪除 RAID 陣列 /dev/{array}"),
            _ => format!("Deleted RAID array /dev/{array}"),
        },
        StorageAction::CreatePool { name, .. } => match lang {
            Lang::Zh => format!("已创建 ZFS 存储池 {name}"),
            Lang::ZhTw => format!("已建立 ZFS 儲存池 {name}"),
            _ => format!("Created ZFS pool {name}"),
        },
        StorageAction::ScrubPool { name } => match lang {
            Lang::Zh => format!("已开始校验存储池 {name}"),
            Lang::ZhTw => format!("已開始校驗儲存池 {name}"),
            _ => format!("Started scrub on pool {name}"),
        },
        StorageAction::DestroyPool { name } => match lang {
            Lang::Zh => format!("已销毁 ZFS 存储池 {name}"),
            Lang::ZhTw => format!("已銷毀 ZFS 儲存池 {name}"),
            _ => format!("Destroyed ZFS pool {name}"),
        },
        StorageAction::SmartTest { device, long } => match lang {
            Lang::Zh => format!(
                "已在 {device} 上启动 {} SMART 自检",
                if *long { "完整" } else { "快速" }
            ),
            Lang::ZhTw => format!(
                "已在 {device} 上啟動 {} SMART 自檢",
                if *long { "完整" } else { "快速" }
            ),
            _ => format!(
                "Started {} SMART self-test on {device}",
                if *long { "long" } else { "short" }
            ),
        },
        StorageAction::GrowRaid { array, device } => match lang {
            Lang::Zh => format!("已开始使用 {device} 扩展 /dev/{array}"),
            Lang::ZhTw => format!("已開始使用 {device} 擴展 /dev/{array}"),
            _ => format!("Started growing /dev/{array} with {device}"),
        },
        StorageAction::ExpandFilesystem { device } => match lang {
            Lang::Zh => format!("已扩展 {device} 上的文件系统"),
            Lang::ZhTw => format!("已擴展 {device} 上的檔案系統"),
            _ => format!("Expanded filesystem on {device}"),
        },
        StorageAction::AddToPool { name, .. } => match lang {
            Lang::Zh => format!("已向 ZFS 存储池 {name} 添加 vdev"),
            Lang::ZhTw => format!("已向 ZFS 儲存池 {name} 新增 vdev"),
            _ => format!("Added vdev to ZFS pool {name}"),
        },
        StorageAction::ReplaceInPool { name, old, new } => match lang {
            Lang::Zh => format!("已开始在 {name} 中用 {new} 替换 {old}"),
            Lang::ZhTw => format!("已開始在 {name} 中用 {new} 取代 {old}"),
            _ => format!("Started replacing {old} with {new} in {name}"),
        },
        StorageAction::AttachToPool {
            name,
            existing,
            new,
        } => match lang {
            Lang::Zh => format!("已将 {new} 附加到 {name} 中的 {existing}"),
            Lang::ZhTw => format!("已將 {new} 附加至 {name} 中的 {existing}"),
            _ => format!("Attached {new} to {existing} in {name}"),
        },
        StorageAction::AddSpare { name, .. } => match lang {
            Lang::Zh => format!("已向 ZFS 存储池 {name} 添加热备盘"),
            Lang::ZhTw => format!("已向 ZFS 儲存池 {name} 新增備援磁碟"),
            _ => format!("Added spare to ZFS pool {name}"),
        },
        StorageAction::RemoveFromPool { name, device } => match lang {
            Lang::Zh => format!("已从 ZFS 存储池 {name} 移除 {device}"),
            Lang::ZhTw => format!("已從 ZFS 儲存池 {name} 移除 {device}"),
            _ => format!("Removed {device} from ZFS pool {name}"),
        },
        StorageAction::OnlineInPool { name, device } => match lang {
            Lang::Zh => format!("已将 ZFS 存储池 {name} 中的 {device} 上线"),
            Lang::ZhTw => format!("已將 ZFS 儲存池 {name} 中的 {device} 上線"),
            _ => format!("Brought {device} online in ZFS pool {name}"),
        },
        StorageAction::GrowPartition { device } => match lang {
            Lang::Zh => format!("已扩展分区 {device}"),
            Lang::ZhTw => format!("已擴展分割區 {device}"),
            _ => format!("Grew partition {device}"),
        },
        StorageAction::Unlock { device } => match lang {
            Lang::Zh => format!("已解锁 LUKS 容器 {device}"),
            Lang::ZhTw => format!("已解鎖 LUKS 容器 {device}"),
            _ => format!("Unlocked LUKS container {device}"),
        },
        StorageAction::Lock { device } => match lang {
            Lang::Zh => format!("已锁定 LUKS 容器 {device}"),
            Lang::ZhTw => format!("已鎖定 LUKS 容器 {device}"),
            _ => format!("Locked LUKS container {device}"),
        },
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
                "unsupportedText": pick_zh_tw(
                    lang,
                    "No SMART-capable disks found on macOS (install smartmontools for SMART health).",
                    "在 macOS 上未找到支持 SMART 的磁盘（请安装 smartmontools）。",
                    "在 macOS 上找不到支援 SMART 的磁碟（請安裝 smartmontools）。",
                ),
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
        match probe_live()? {
            ProbeOutcome::UnsupportedOs(os) if os.eq_ignore_ascii_case("darwin") => {
                Ok(load_darwin_smart_ui(lang))
            }
            ProbeOutcome::UnsupportedOs(os) => Ok(patch_from(json!({
                "unsupportedText": match lang {
                    Lang::Zh => format!("存储管理仅支持 Linux（检测到: {os}）。"),
                    Lang::ZhTw => format!("儲存管理僅支援 Linux（偵測到: {os}）。"),
                    _ => format!("Storage management is only supported on Linux (detected: {os})."),
                },
                "smartLocked": false,
                "activityNotice": "",
                "disks": [],
                "volumes": [],
                "raidArrays": [],
                "zfsPools": [],
            }))),
            ProbeOutcome::MissingLsblk => Ok(patch_from(json!({
                "unsupportedText": pick_zh_tw(
                    lang,
                    "lsblk is unavailable or returned invalid JSON. Storage management requires util-linux on Linux.",
                    "lsblk 不可用或返回无效 JSON。存储管理需要 Linux 上的 util-linux。",
                    "lsblk 無法使用或傳回無效 JSON。儲存管理需要 Linux 上的 util-linux。",
                ),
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
        // Always re-probe fresh state right before executing any root mutation.
        let ProbeOutcome::Ready { view, .. } = probe_live()? else {
            let mut res = patch_from(json!({
                "secretPass": "",
                "secretPassConfirm": "",
                "confirmInput": "",
            }))
            .toast(
                UiTone::Danger,
                pick_zh_tw(
                    lang,
                    "Failed to read latest storage state",
                    "读取最新存储状态失败",
                    "讀取最新儲存狀態失敗",
                ),
            );
            if close_sheet {
                res = res.effect(UiEffect::CloseSheet);
            }
            return Ok(res);
        };
        if let Err(err) = model::check(&view, action) {
            return Ok(patch_from(json!({
                "secretPass": "",
                "secretPassConfirm": "",
            }))
            .toast(UiTone::Danger, truncate_utf8(&err.message(), 512)));
        }

        let (script, stdin_secret) = if action.needs_key() {
            let Some(pw) = passphrase else {
                return Ok(patch_from(json!({
                    "secretPass": "",
                    "secretPassConfirm": "",
                }))
                .toast(UiTone::Danger, model::StorageError::KeyRequired.message()));
            };
            if !model::passphrase_ok(pw) {
                return Ok(patch_from(json!({
                    "secretPass": "",
                    "secretPassConfirm": "",
                }))
                .toast(UiTone::Danger, model::StorageError::InvalidPassphrase.message()));
            }
            match action.script_for_stdin() {
                Ok(s) => (s, Some(pw.as_bytes())),
                Err(e) => {
                    return Ok(patch_from(json!({
                        "secretPass": "",
                        "secretPassConfirm": "",
                    }))
                    .toast(UiTone::Danger, e.message()));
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
                    .toast(UiTone::Danger, e.message()));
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
                    truncate_utf8(
                        &match lang {
                            Lang::Zh => format!("操作失败: {err:?}"),
                            Lang::ZhTw => format!("操作失敗: {err:?}"),
                            _ => format!("Action failed: {err:?}"),
                        },
                        512,
                    ),
                ));
            }
        };

        if out.code != 0 {
            let msg = if !out.stderr.trim().is_empty() {
                out.stderr.trim().to_string()
            } else if !out.stdout.trim().is_empty() {
                out.stdout.trim().to_string()
            } else {
                match lang {
                    Lang::Zh => format!("命令退出，状态码 {}", out.code),
                    Lang::ZhTw => format!("命令退出，狀態碼 {}", out.code),
                    _ => format!("Command exited with code {}", out.code),
                }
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
            res = res.effect(UiEffect::CloseSheet);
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
                                    truncate_utf8(
                                        &match lang {
                                            Lang::Zh => format!("已跳过 SMART 读取: {err:?}"),
                                            Lang::ZhTw => format!("已略過 SMART 讀取: {err:?}"),
                                            _ => format!("SMART read skipped: {err:?}"),
                                        },
                                        512,
                                    ),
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
                            res.toast(
                                UiTone::Success,
                                pick_zh_tw(
                                    lang,
                                    "SMART disk health updated",
                                    "SMART 磁盘健康状态已更新",
                                    "SMART 磁碟健康狀態已更新",
                                ),
                            )
                        }
                        _ => load_full_ui(lang)?,
                    }
                }
                "open_schedule" => handle_open_schedule(&payload, lang),
                "save_schedule" => {
                    let task_id = str_field(&payload, "activeDevice");
                    if Maintenance::from_id(task_id).is_none() {
                        return UiActionResult::new()
                            .toast(
                                UiTone::Warning,
                                pick_zh_tw(lang, "Unknown maintenance task", "未知维护任务", "未知維護工作"),
                            )
                            .to_json()
                            .map_err(|e| Error::Internal(e.to_string()));
                    }
                    let every_raw = str_field(&payload, "formLayout");
                    let at_time = str_field(&payload, "formName").trim();
                    let cadence = match every_raw {
                        "weekly" => {
                            let Some((hour, minute)) = parse_hhmm(at_time) else {
                                return UiActionResult::new()
                                    .toast(
                                        UiTone::Warning,
                                        pick_zh_tw(lang, "Invalid time (HH:MM)", "无效时间 (HH:MM)", "無效時間 (HH:MM)"),
                                    )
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
                                    .toast(
                                        UiTone::Warning,
                                        pick_zh_tw(lang, "Invalid day of week (0-6)", "无效星期 (0-6)", "無效星期 (0-6)"),
                                    )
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
                                    .toast(
                                        UiTone::Warning,
                                        pick_zh_tw(lang, "Invalid time (HH:MM)", "无效时间 (HH:MM)", "無效時間 (HH:MM)"),
                                    )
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
                                    .toast(
                                        UiTone::Warning,
                                        pick_zh_tw(lang, "Invalid day of month (1-28)", "无效日期 (1-28)", "無效日期 (1-28)"),
                                    )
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
                                .toast(
                                    UiTone::Warning,
                                    pick_zh_tw(
                                        lang,
                                        "Invalid schedule cadence",
                                        "无效的维护频率",
                                        "無效的維護頻率",
                                    ),
                                )
                                .to_json()
                                .map_err(|e| Error::Internal(e.to_string()));
                        }
                    };
                    match schedule::set(task_id, cadence) {
                        Ok(rows) => patch_from(json!({
                            "maintenanceTasks": map_maintenance_rows(rows, lang),
                        }))
                        .effect(UiEffect::CloseSheet)
                        .toast(
                            UiTone::Success,
                            pick_zh_tw(lang, "Maintenance schedule saved", "维护计划已保存", "維護排程已儲存"),
                        ),
                        Err(err) => {
                            let reason = error_code_string(&err);
                            UiActionResult::new().toast(
                                UiTone::Danger,
                                truncate_utf8(
                                    &match lang {
                                        Lang::Zh => format!("计划保存失败: {reason}"),
                                        Lang::ZhTw => format!("排程儲存失敗: {reason}"),
                                        _ => format!("Schedule failed: {reason}"),
                                    },
                                    512,
                                ),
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
                        .toast(
                            UiTone::Success,
                            pick_zh_tw(lang, "Maintenance task started", "维护任务已启动", "維護工作已啟動"),
                        ),
                        Err(err) => {
                            let reason = error_code_string(&err);
                            let msg = if reason == "sudoNeedsPassword" {
                                pick_zh_tw(
                                    lang,
                                    "Unattended run requires root or NOPASSWD sudoers",
                                    "后台运行需要 root 或 NOPASSWD sudoers 配置",
                                    "背景執行需要 root 或 NOPASSWD sudoers 設定",
                                )
                                .to_string()
                            } else {
                                match lang {
                                    Lang::Zh => format!("维护任务失败: {reason}"),
                                    Lang::ZhTw => format!("維護工作失敗: {reason}"),
                                    _ => format!("Maintenance failed: {reason}"),
                                }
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
                                .toast(
                                    UiTone::Danger,
                                    pick_zh_tw(lang, "Unknown storage operation", "未知存储操作", "未知儲存操作"),
                                )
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
                        .effect(UiEffect::CloseSheet)
                        .toast(
                            UiTone::Danger,
                            pick_zh_tw(lang, "Invalid pending storage action", "待执行的存储操作无效", "待執行的儲存操作無效"),
                        )
                        .to_json()
                        .map_err(|e| Error::Internal(e.to_string()));
                    };
                    let Some(expected) = expected_confirm_for_action(&action) else {
                        return patch_from(json!({
                            "secretPass": "",
                            "secretPassConfirm": "",
                            "confirmInput": "",
                        }))
                        .effect(UiEffect::CloseSheet)
                        .toast(
                            UiTone::Danger,
                            pick_zh_tw(lang, "Action does not support confirmation", "此操作不支持确认", "此操作不支援確認"),
                        )
                        .to_json()
                        .map_err(|e| Error::Internal(e.to_string()));
                    };
                    let typed = str_field(&payload, "confirmInput").trim();
                    if expected.is_empty() || typed != expected {
                        return UiActionResult::new()
                            .toast(
                                UiTone::Warning,
                                match lang {
                                    Lang::Zh => format!("请输入 '{expected}' 以确认"),
                                    Lang::ZhTw => format!("請輸入 '{expected}' 以確認"),
                                    _ => format!("Type '{expected}' exactly to confirm"),
                                },
                            )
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
                _ => UiActionResult::new().toast(
                    UiTone::Warning,
                    match lang {
                        Lang::Zh => format!("未知操作: {action_id}"),
                        Lang::ZhTw => format!("未知操作: {action_id}"),
                        _ => format!("Unknown action: {action_id}"),
                    },
                ),
            };
            result
                .to_json()
                .map_err(|e| Error::Internal(e.to_string()))
        }

        fn card() -> Result<String, Error> {
            let lang = Lang::from_tag(&sbm::app::host::locale());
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
                        UiNode::Badge {
                            text: match lang {
                                Lang::Zh => format!("{} 块磁盘 · {}", phys.len(), format_bytes(total)),
                                Lang::ZhTw => format!("{} 顆磁碟 · {}", phys.len(), format_bytes(total)),
                                _ => format!("{} disks · {}", phys.len(), format_bytes(total)),
                            },
                            text_key: None,
                            icon: Some("storage".into()),
                            tone: Some(if degraded > 0 {
                                UiTone::Danger
                            } else {
                                UiTone::Success
                            }),
                        },
                        UiNode::Text {
                            text: match lang {
                                Lang::Zh => format!("{mounted} 已挂载 · {} 空闲", view.free.len()),
                                Lang::ZhTw => format!("{mounted} 已掛載 · {} 空閒", view.free.len()),
                                _ => format!("{mounted} mounted · {} free", view.free.len()),
                            },
                            text_key: None,
                            style: Some("caption".into()),
                            monospace: false,
                            tone: None,
                        },
                    ];
                    if let Some(sb) = smart_badge {
                        badge_row.push(sb);
                    }
                    let mut children = vec![UiNode::row(8.0, badge_row)];
                    if degraded > 0 {
                        children.push(UiNode::Banner {
                            icon: Some("warning".into()),
                            label: pick_zh_tw(lang, "DEGRADED", "降级", "降級").into(),
                            title: match lang {
                                Lang::Zh => format!("{degraded} 个 RAID/ZFS 卷已降级"),
                                Lang::ZhTw => format!("{degraded} 個 RAID/ZFS 卷已降級"),
                                _ => format!("{degraded} RAID/ZFS volume(s) degraded"),
                            },
                            title_key: None,
                            trailing: None,
                            trailing_key: None,
                            monospace: false,
                            tone: Some(UiTone::Danger),
                            action: None,
                        });
                    }
                    UiNode::column(8.0, children)
                }
                ProbeOutcome::UnsupportedOs(_) => match cached_smart_summary_badge(lang) {
                    Some(sb) => UiNode::row(8.0, vec![sb]),
                    None => UiNode::Hidden,
                },
                ProbeOutcome::MissingLsblk => match cached_smart_summary_badge(lang) {
                    Some(sb) => UiNode::row(8.0, vec![sb]),
                    None => UiNode::Text {
                        text: pick_zh_tw(lang, "lsblk unavailable", "lsblk 不可用", "lsblk 無法使用").into(),
                        text_key: None,
                        style: Some("caption".into()),
                        monospace: false,
                        tone: None,
                    },
                },
            };
            serde_json::to_string(&node).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    fn cached_smart_summary_badge(lang: Lang) -> Option<UiNode> {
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
            (
                match lang {
                    Lang::Zh => format!("SMART 故障 ({failed}){temp_suffix}"),
                    Lang::ZhTw => format!("SMART 故障 ({failed}){temp_suffix}"),
                    _ => format!("SMART fail ({failed}){temp_suffix}"),
                },
                UiTone::Danger,
            )
        } else if warning > 0 {
            (
                match lang {
                    Lang::Zh => format!("SMART 损耗 ({warning}){temp_suffix}"),
                    Lang::ZhTw => format!("SMART 損耗 ({warning}){temp_suffix}"),
                    _ => format!("SMART wear ({warning}){temp_suffix}"),
                },
                UiTone::Warning,
            )
        } else {
            (
                match lang {
                    Lang::Zh => format!("SMART 正常 ({healthy}){temp_suffix}"),
                    Lang::ZhTw => format!("SMART 正常 ({healthy}){temp_suffix}"),
                    _ => format!("SMART pass ({healthy}){temp_suffix}"),
                },
                UiTone::Success,
            )
        };
        Some(UiNode::Badge {
            text: label,
            text_key: None,
            icon: Some("health_and_safety".into()),
            tone: Some(tone),
        })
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
}
