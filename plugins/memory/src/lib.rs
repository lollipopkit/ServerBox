//! Standalone `serverbox.memory` plugin for ServerBox App & Monitor.
//!
//! Zero host crate dependencies (`sbm_parser` is NOT imported) and zero `regex`
//! dependency. Exports:
//! - `probes.spec` / `probes.parse`: Slow-tier non-root physical memory probes
//!   across Linux, macOS, and Windows publishing `plugin.serverbox.memory.*`.
//! - `ui.card`: Compact physical memory summary card (`cardSlot: "hardware"`);
//!   returns `UiNode::Hidden` when the host exposes no DMI/memory hardware.
//! - `ui.spec` / `ui.action`: Reactive Memory Hardware page with slot summary
//!   stats, on-demand root elevation banner (Linux/BSD DMI), slot filter,
//!   per-slot list, and detailed DIMM inspector sheet.

pub mod model;

use model::{MemoryInventory, MemorySlot, format_bytes, format_voltage, sanitize_username};
use sbm_plugin_sdk::{
    UiActionResult, UiActionSpec, UiDerived, UiDerivedOp, UiHeaderAction, UiNode, UiOption,
    UiSheetSpec, UiSpec, UiTone,
    i18n::{Lang, pick_zh_tw},
};
use serde_json::{Value, json};

const MAX_UI_SLOTS: usize = 256;
#[cfg(target_arch = "wasm32")]
const MEMORY_PROBE_VER: f64 = 2.0;

fn patch_from(obj: Value) -> UiActionResult {
    UiActionResult::from_object(obj)
}

pub use sbm_plugin_sdk::text::truncate_utf8;

fn default_locked_hint(lang: Lang) -> &'static str {
    pick_zh_tw(
        lang,
        "Root privileges are required to read physical memory modules.",
        "读取物理内存条信息需要 root 权限。",
        "讀取實體記憶體條資訊需要 root 權限。",
    )
}

pub fn dmi_access_hint(locked_user: Option<&str>, lang: Lang) -> String {
    if let Some(user) = locked_user.and_then(sanitize_username) {
        // Linux sysfs (`kernfs`) supports chgrp/chmod on /sys/firmware/dmi/tables/DMI
        // (unlike POSIX ACL `setfacl`, which kernfs rejects with EOPNOTSUPP).
        // Use `<group>` rather than assuming a group shares the username.
        return match lang {
            Lang::Zh => format!(
                "请以 root 运行、为 {user} 配置 sudo，或授予其所属组读取权限（如 chgrp <group> /sys/firmware/dmi/tables/DMI && chmod 0440 /sys/firmware/dmi/tables/DMI）。"
            ),
            Lang::ZhTw => format!(
                "請以 root 執行、為 {user} 設定 sudo，或授予其所屬群組讀取權限（如 chgrp <group> /sys/firmware/dmi/tables/DMI && chmod 0440 /sys/firmware/dmi/tables/DMI）。"
            ),
            _ => format!(
                "Run as root, configure sudo for {user}, or grant a group containing {user} read access (e.g. chgrp <group> /sys/firmware/dmi/tables/DMI && chmod 0440 /sys/firmware/dmi/tables/DMI)."
            ),
        };
    }
    pick_zh_tw(
        lang,
        "Run as root or connect with an account that has sudo privileges.",
        "请以 root 运行，或使用具备 sudo 权限的账号连接。",
        "請以 root 執行，或使用具備 sudo 權限的帳號連接。",
    )
    .to_string()
}

pub fn build_spec(lang: Lang) -> UiSpec {
    let root = UiNode::cond("dmiLocked")
        .truthy(true)
        .then(vec![
            UiNode::empty_builder(pick_zh_tw(
                lang,
                "Root required",
                "需要 root 权限",
                "需要 root 權限",
            ))
            .subtitle_key("lockedHint")
            .icon("lock")
            .action(
                pick_zh_tw(lang, "Unlock", "解锁", "解鎖"),
                UiActionSpec::remote("load_root").with_send_keys(["lockedUser"]),
            )
            .build(),
        ])
        .otherwise(vec![UiNode::column(
            10.0,
            vec![
                UiNode::row(
                    8.0,
                    vec![
                        UiNode::stat(pick_zh_tw(lang, "Slots", "插槽", "插槽"))
                            .value_key("slotsValue")
                            .delta_key("slotsDelta")
                            .build(),
                        UiNode::stat(pick_zh_tw(lang, "Capacity", "容量", "容量"))
                            .value_key("capacityValue")
                            .delta_key("capacityDelta")
                            .build(),
                        UiNode::stat(pick_zh_tw(lang, "Speed", "频率", "頻率"))
                            .value_key("speedValue")
                            .delta_key("speedDelta")
                            .build(),
                    ],
                ),
                UiNode::search_bar(
                    "mem_search",
                    "query",
                    pick_zh_tw(
                        lang,
                        "Filter by vendor, model, locator, or type...",
                        "按厂商、型号、插槽或规格筛选...",
                        "依廠商、型號、插槽或規格篩選...",
                    ),
                ),
                UiNode::chip_group(
                    "slot_filter",
                    vec![
                        UiOption::new("all", pick_zh_tw(lang, "All", "全部", "全部")),
                        UiOption::new(
                            "installed",
                            pick_zh_tw(lang, "Installed", "已安装", "已安裝"),
                        ),
                        UiOption::new("empty", pick_zh_tw(lang, "Empty", "空插槽", "空插槽")),
                    ],
                )
                .selected(["all"])
                .bind("slotFilter")
                .build(),
                UiNode::section_header_bound(
                    pick_zh_tw(lang, "Memory Modules", "内存条", "記憶體模組"),
                    "filteredCount",
                ),
                UiNode::item_list("mem_slot_list", "filteredRows", "id", "title")
                    .subtitle_field("subtitle")
                    .subtitle_monospace(true)
                    .badge_field("badge")
                    .tag_field("tag")
                    .meta_field("meta")
                    .row_action(
                        UiActionSpec::remote("inspect_slot")
                            .with_from_row("id", "id")
                            .with_send_keys(["rawInventoryJson"]),
                    )
                    .empty_text(pick_zh_tw(
                        lang,
                        "No physical memory module data available on this host",
                        "此主机无可用物理内存条信息",
                        "此主機無可用實體記憶體條資訊",
                    ))
                    .empty_icon("memory_alt")
                    .build(),
            ],
        )])
        .build();

    let inspect_sheet = UiSheetSpec::new(
        pick_zh_tw(lang, "Memory Module", "内存条详情", "記憶體模組詳情"),
        UiNode::column(
            8.0,
            vec![
                UiNode::text_bound("sheetTitle").style("title").build(),
                UiNode::item_list("mem_facts", "sheetFacts", "id", "k")
                    .badge_field("v")
                    .empty_text(pick_zh_tw(
                        lang,
                        "No module details available",
                        "暂无详情数据",
                        "暫無詳情資料",
                    ))
                    .build(),
            ],
        ),
    );

    UiSpec::new(root)
        .init_action("init")
        .refresh_action("refresh")
        .header_action(UiHeaderAction::new(
            "refresh",
            pick_zh_tw(lang, "Refresh", "刷新", "重新整理"),
            "refresh",
            UiActionSpec::remote("refresh"),
        ))
        .state("query", json!(""))
        .state("slotFilter", json!("all"))
        .state("dmiLocked", json!(false))
        .state("lockedUser", json!(""))
        .state("lockedHint", json!(default_locked_hint(lang)))
        .state("slotsValue", json!("--"))
        .state("slotsDelta", json!(""))
        .state("capacityValue", json!("--"))
        .state("capacityDelta", json!(""))
        .state("speedValue", json!("--"))
        .state("speedDelta", json!(""))
        .state("rows", json!([]))
        .state("rawInventoryJson", json!("{}"))
        .state("sheetTitle", json!(""))
        .state("sheetFacts", json!([]))
        .sheet("slot_detail", inspect_sheet)
        .derived(
            UiDerived::new("filteredRows", "rows")
                .op(
                    UiDerivedOp::filter_eq("status")
                        .with_value_key("slotFilter")
                        .with_ignore_values(["all"]),
                )
                .op(UiDerivedOp::search(
                    "query",
                    ["title", "subtitle", "badge", "tag", "meta"],
                )),
        )
        .derived(UiDerived::new("filteredCount", "filteredRows").op(UiDerivedOp::count()))
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum TitleSource {
    VendorPart,
    Locator,
    MemType,
    Size,
    None,
}

fn slot_title_and_source(slot: &MemorySlot, lang: Lang) -> (String, TitleSource) {
    if !slot.populated {
        if let Some(loc) = slot.locator.as_deref().or(slot.bank_locator.as_deref()) {
            return (loc.to_string(), TitleSource::Locator);
        }
        return (
            pick_zh_tw(lang, "Empty slot", "空插槽", "空插槽").to_string(),
            TitleSource::None,
        );
    }
    let mut vendor_part = Vec::new();
    if let Some(m) = &slot.manufacturer {
        vendor_part.push(m.as_str());
    }
    if let Some(p) = &slot.part_number {
        vendor_part.push(p.as_str());
    }
    if !vendor_part.is_empty() {
        return (vendor_part.join(" · "), TitleSource::VendorPart);
    }
    if let Some(loc) = slot.locator.as_deref().or(slot.bank_locator.as_deref()) {
        return (loc.to_string(), TitleSource::Locator);
    }
    if let Some(ty) = &slot.mem_type {
        return (ty.clone(), TitleSource::MemType);
    }
    if slot.size_bytes > 0 {
        return (format_bytes(slot.size_bytes), TitleSource::Size);
    }
    ("--".to_string(), TitleSource::None)
}

pub fn build_rows(inv: &MemoryInventory, lang: Lang) -> Vec<Value> {
    let empty_label = pick_zh_tw(lang, "Empty", "空闲", "空閒");
    let mut rows: Vec<Value> = inv
        .slots
        .iter()
        .take(MAX_UI_SLOTS)
        .map(|slot| {
            let (title, source) = slot_title_and_source(slot, lang);
            if !slot.populated {
                let mut sub = vec![
                    pick_zh_tw(lang, "No module installed", "未安装内存条", "未安裝記憶體條")
                        .to_string(),
                ];
                if let Some(bank) = &slot.bank_locator
                    && slot.locator.is_some()
                    && slot.locator.as_deref() != Some(bank.as_str())
                {
                    sub.push(bank.clone());
                }
                return json!({
                    "id": truncate_utf8(&slot.id, 64),
                    "title": truncate_utf8(&title, 96),
                    "subtitle": truncate_utf8(&sub.join(" · "), 160),
                    "badge": empty_label,
                    "tag": "",
                    "meta": slot.form_factor.clone().unwrap_or_default(),
                    "status": "empty",
                });
            }

            // Subtitle only carries details not already shown in title/badge/tag/meta.
            let mut sub = Vec::new();
            if source != TitleSource::Locator
                && let Some(loc) = slot.locator.as_deref().or(slot.bank_locator.as_deref())
            {
                sub.push(loc.to_string());
            }
            if let Some(bank) = &slot.bank_locator
                && slot.locator.is_some()
                && slot.locator.as_deref() != Some(bank.as_str())
            {
                sub.push(bank.clone());
            }
            if let Some(ff) = &slot.form_factor {
                sub.push(ff.clone());
            }
            if let Some(mv) = slot.voltage_mv {
                sub.push(format_voltage(mv));
            }
            if let Some(rated) = slot.rated_speed_mts {
                sub.push(match lang {
                    Lang::Zh => format!("标称 {rated} MT/s"),
                    Lang::ZhTw => format!("標稱 {rated} MT/s"),
                    _ => format!("Rated {rated} MT/s"),
                });
            }

            let badge = if slot.size_bytes > 0 {
                format_bytes(slot.size_bytes)
            } else {
                "--".into()
            };
            let tag = if source == TitleSource::MemType {
                String::new()
            } else {
                slot.mem_type.clone().unwrap_or_default()
            };
            let meta = slot
                .speed_mts
                .map(|s| format!("{s} MT/s"))
                .unwrap_or_default();

            json!({
                "id": truncate_utf8(&slot.id, 64),
                "title": truncate_utf8(&title, 96),
                "subtitle": truncate_utf8(&sub.join(" · "), 160),
                "badge": truncate_utf8(&badge, 32),
                "tag": truncate_utf8(&tag, 24),
                "meta": truncate_utf8(&meta, 32),
                "status": "installed",
            })
        })
        .collect();

    // Windows WMI only returns populated sticks; append placeholder rows for
    // remaining empty slots when total_slots > slots.len() so the Empty chip
    // filter stays accurate.
    if let Some(total) = inv.effective_total_slots() {
        let missing = (total as usize).saturating_sub(inv.slots.len());
        for i in 0..missing.min(MAX_UI_SLOTS.saturating_sub(rows.len())) {
            let slot_num = inv.slots.len() + i + 1;
            rows.push(json!({
                "id": format!("empty:{slot_num}"),
                "title": match lang {
                    Lang::Zh => format!("空插槽 #{slot_num}"),
                    Lang::ZhTw => format!("空插槽 #{slot_num}"),
                    _ => format!("Empty Slot #{slot_num}"),
                },
                "subtitle": pick_zh_tw(lang, "No module installed", "未安装内存条", "未安裝記憶體條"),
                "badge": empty_label,
                "tag": "",
                "meta": "",
                "status": "empty",
            }));
        }
    }
    rows
}

pub fn build_refresh_patch(inv: &MemoryInventory, lang: Lang) -> UiActionResult {
    let installed = inv.populated_count();
    let slots_value = match inv.effective_total_slots() {
        Some(total) => format!("{installed} / {total}"),
        None if inv.unified && installed > 0 => {
            pick_zh_tw(lang, "Unified", "统一内存", "統一記憶體").to_string()
        }
        None if installed > 0 => format!("{installed}"),
        None => "--".to_string(),
    };
    let slots_delta = if let Some(total) = inv.effective_total_slots() {
        let empty = total.saturating_sub(installed as u32);
        if empty == 0 {
            pick_zh_tw(lang, "Full", "已插满", "已插滿").to_string()
        } else {
            match lang {
                Lang::Zh => format!("{empty} 空闲"),
                Lang::ZhTw => format!("{empty} 空閒"),
                _ => format!("{empty} free"),
            }
        }
    } else {
        String::new()
    };

    let total_bytes = inv.total_installed_bytes();
    let capacity_value = if total_bytes > 0 {
        format_bytes(total_bytes)
    } else {
        "--".to_string()
    };
    let capacity_delta = inv
        .max_capacity_bytes
        .filter(|&m| m >= total_bytes && m > 0)
        .map(|m| match lang {
            Lang::Zh => format!("最大 {}", format_bytes(m)),
            Lang::ZhTw => format!("最大 {}", format_bytes(m)),
            _ => format!("Max {}", format_bytes(m)),
        })
        .unwrap_or_default();

    let speed_value = match inv.operating_speed_mts() {
        Some(min) if inv.has_mixed_speeds() => {
            let max = inv
                .slots
                .iter()
                .filter(|s| s.populated)
                .filter_map(|s| s.speed_mts)
                .max()
                .unwrap_or(min);
            format!("{min}–{max} MT/s")
        }
        Some(s) => format!("{s} MT/s"),
        None => inv.common_type().unwrap_or("--").to_string(),
    };
    let mut speed_delta_parts = Vec::new();
    if inv.operating_speed_mts().is_some()
        && let Some(ty) = inv.common_type()
    {
        speed_delta_parts.push(ty.to_string());
    }
    if let Some(ecc) = inv.ecc.as_deref()
        && !ecc.eq_ignore_ascii_case("None")
    {
        speed_delta_parts.push(ecc.to_string());
    }

    let mut bounded = inv.clone();
    bounded.slots.truncate(MAX_UI_SLOTS);
    let raw_json = serde_json::to_string(&bounded).unwrap_or_else(|_| "{}".into());
    let locked = inv.requires_root && installed == 0;
    patch_from(json!({
        "dmiLocked": locked,
        "lockedUser": if locked { inv.locked_user.as_deref().unwrap_or("") } else { "" },
        "lockedHint": default_locked_hint(lang),
        "slotsValue": slots_value,
        "slotsDelta": slots_delta,
        "capacityValue": capacity_value,
        "capacityDelta": capacity_delta,
        "speedValue": speed_value,
        "speedDelta": speed_delta_parts.join(" · "),
        "rows": build_rows(inv, lang),
        "rawInventoryJson": raw_json,
    }))
}

pub fn build_inspect_patch(payload: &Value, lang: Lang) -> UiActionResult {
    let target_id = payload
        .get("id")
        .and_then(Value::as_str)
        .or_else(|| {
            payload
                .get("item")
                .and_then(|i| i.get("id"))
                .and_then(Value::as_str)
        })
        .unwrap_or("");
    let inv: MemoryInventory = payload
        .get("rawInventoryJson")
        .and_then(Value::as_str)
        .or_else(|| {
            payload
                .get("state")
                .and_then(|s| s.get("rawInventoryJson"))
                .and_then(Value::as_str)
        })
        .and_then(|raw| serde_json::from_str(raw).ok())
        .unwrap_or_default();

    let synthesized_empty = target_id
        .strip_prefix("empty:")
        .and_then(|num| num.parse::<u32>().ok())
        .map(|num| MemorySlot {
            id: target_id.to_string(),
            locator: Some(match lang {
                Lang::Zh | Lang::ZhTw => format!("空插槽 #{num}"),
                _ => format!("Empty Slot #{num}"),
            }),
            populated: false,
            ..MemorySlot::default()
        });
    let slot = inv
        .slots
        .iter()
        .find(|s| s.id == target_id || truncate_utf8(&s.id, 64) == target_id)
        .or(synthesized_empty.as_ref());
    let Some(slot) = slot else {
        return UiActionResult::new();
    };

    let (title, _) = slot_title_and_source(slot, lang);
    let mut facts = Vec::new();
    let mut push_fact = |k: &str, v: String| {
        let idx = facts.len();
        facts.push(json!({
            "id": format!("f{idx}"),
            "k": k,
            "v": truncate_utf8(&v, 96),
        }));
    };

    if let Some(loc) = &slot.locator {
        push_fact(pick_zh_tw(lang, "Slot", "插槽", "插槽"), loc.clone());
    }
    if let Some(bank) = &slot.bank_locator {
        push_fact(pick_zh_tw(lang, "Bank", "通道 / Bank", "通道 / Bank"), bank.clone());
    }
    if !slot.populated {
        push_fact(
            pick_zh_tw(lang, "Status", "状态", "狀態"),
            pick_zh_tw(lang, "Empty", "空闲", "空閒").to_string(),
        );
        if let Some(ff) = &slot.form_factor {
            push_fact(
                pick_zh_tw(lang, "Form Factor", "外形规格", "外形規格"),
                ff.clone(),
            );
        }
    } else {
        if let Some(mfg) = &slot.manufacturer {
            push_fact(pick_zh_tw(lang, "Manufacturer", "厂商", "廠商"), mfg.clone());
        }
        if let Some(pn) = &slot.part_number {
            push_fact(pick_zh_tw(lang, "Part Number", "型号", "型號"), pn.clone());
        }
        if slot.size_bytes > 0 {
            push_fact(
                pick_zh_tw(lang, "Capacity", "容量", "容量"),
                format_bytes(slot.size_bytes),
            );
        }
        if let Some(ty) = &slot.mem_type {
            push_fact(pick_zh_tw(lang, "Type", "类型", "類型"), ty.clone());
        }
        if let Some(ff) = &slot.form_factor {
            push_fact(pick_zh_tw(lang, "Form Factor", "外形规格", "外形規格"), ff.clone());
        }
        if let Some(speed) = slot.speed_mts {
            push_fact(
                pick_zh_tw(lang, "Operating Speed", "运行频率", "執行頻率"),
                format!("{speed} MT/s"),
            );
        }
        if let Some(rated) = slot.rated_speed_mts {
            push_fact(
                pick_zh_tw(lang, "Rated Speed", "标称频率", "標稱頻率"),
                format!("{rated} MT/s"),
            );
        }
        if let Some(mv) = slot.voltage_mv {
            push_fact(
                pick_zh_tw(lang, "Voltage", "电压", "電壓"),
                format_voltage(mv),
            );
        }
    }
    if let Some(ecc) = &inv.ecc {
        // Avoid setting badge == title ("ECC" == "ECC"), which renderers hide.
        let ecc_display = if ecc.eq_ignore_ascii_case("ecc") {
            pick_zh_tw(lang, "Enabled", "已启用", "已啟用").to_string()
        } else if ecc.eq_ignore_ascii_case("none") {
            pick_zh_tw(lang, "None", "无", "無").to_string()
        } else {
            ecc.clone()
        };
        push_fact("ECC", ecc_display);
    }
    if let Some(max) = inv.max_capacity_bytes {
        push_fact(
            pick_zh_tw(lang, "Max Supported", "最大支持容量", "最大支援容量"),
            format_bytes(max),
        );
    }

    patch_from(json!({
        "sheetTitle": truncate_utf8(&title, 96),
        "sheetFacts": facts,
    }))
    .open_sheet("slot_detail")
}

pub fn build_card_node(
    installed_count: usize,
    total_slots: Option<u32>,
    total_bytes: u64,
    summary: Option<&str>,
    requires_root: bool,
    lang: Lang,
) -> UiNode {
    if installed_count == 0 {
        if requires_root {
            return UiNode::row(
                8.0,
                vec![
                    UiNode::badge("DMI")
                        .icon("lock")
                        .tone(UiTone::Warning)
                        .build(),
                    UiNode::text(pick_zh_tw(
                        lang,
                        "Root required",
                        "需要 root 权限",
                        "需要 root 權限",
                    ))
                    .style("caption")
                    .build(),
                ],
            );
        }
        return UiNode::hidden();
    }

    let mut row = Vec::new();
    if total_bytes > 0 {
        row.push(
            UiNode::badge(format_bytes(total_bytes))
                .icon("memory_alt")
                .tone(UiTone::Info)
                .build(),
        );
    }
    if let Some(total) = total_slots.filter(|&t| t > 0) {
        let shown_total = total.max(installed_count as u32);
        row.push(
            UiNode::badge(match lang {
                Lang::Zh => format!("{installed_count}/{shown_total} 插槽"),
                Lang::ZhTw => format!("{installed_count}/{shown_total} 插槽"),
                _ => format!("{installed_count}/{shown_total} slots"),
            })
            .tone(UiTone::Neutral)
            .build(),
        );
    }
    let caption = match summary {
        Some(s) if !s.is_empty() => s.to_string(),
        _ => match (installed_count, lang) {
            (1, Lang::Zh) => "1 根内存".to_string(),
            (1, Lang::ZhTw) => "1 條記憶體".to_string(),
            (1, _) => "1 module".to_string(),
            (n, Lang::Zh) => format!("{n} 根内存"),
            (n, Lang::ZhTw) => format!("{n} 條記憶體"),
            (n, _) => format!("{n} modules"),
        },
    };
    row.push(UiNode::text(caption).style("caption").build());
    UiNode::row(8.0, row)
}

#[cfg(target_arch = "wasm32")]
mod guest {
    use super::*;

    wit_bindgen::generate!({
        world: "serverbox:memory/memory@0.1.0",
        path: ["../../crates/sbm_app_runtime/wit", "wit"],
        generate_all,
    });

    use exports::sbm::app::{probes, ui};
    use exports::serverbox::memory::api;
    use sbm::app::types::{Error, Os};
    use sbm::app::{host, metrics, root, shell};

    fn current_lang() -> Lang {
        Lang::from_tag(&host::locale())
    }

    struct MemoryPlugin;

    fn probe_live_non_root() -> Result<MemoryInventory, Error> {
        let out = shell::exec(model::LIVE_POSIX_MEM_HW_CMD, None)?;
        let stdout = String::from_utf8_lossy(&out.stdout);
        let trimmed = stdout.trim_start_matches('\u{FEFF}').trim();
        if trimmed.is_empty() && out.status != 0 {
            // Fallback for native Windows hosts where `cmd.exe` rejects POSIX syntax.
            let win_out = shell::exec(model::WINDOWS_MEM_HW_CMD, None)?;
            let win_stdout = String::from_utf8_lossy(&win_out.stdout);
            if win_stdout.trim_start_matches('\u{FEFF}').trim().is_empty() && win_out.status != 0 {
                return Err(Error::Internal("memory live probe failed".into()));
            }
            return Ok(model::parse_auto(&win_stdout));
        }
        Ok(model::parse_auto(&stdout))
    }

    fn probe_live_root() -> Result<MemoryInventory, Error> {
        let out = root::exec(model::LINUX_ROOT_MEM_HW_CMD)?;
        let stdout = String::from_utf8_lossy(&out.stdout);
        if stdout.trim_start_matches('\u{FEFF}').trim().is_empty() && out.status != 0 {
            let stderr = String::from_utf8_lossy(&out.stderr);
            let msg = stderr.trim();
            return Err(Error::Internal(if msg.is_empty() {
                "root memory probe failed".into()
            } else {
                truncate_utf8(msg, 240)
            }));
        }
        Ok(model::parse_auto(&stdout))
    }

    fn publish_inventory(inv: &MemoryInventory) -> Result<(), Error> {
        let installed = inv.populated_count();
        let samples = vec![
            metrics::MetricSample {
                key: "plugin.serverbox.memory.installed_count".into(),
                labels: Vec::new(),
                value: metrics::MetricValue::Gauge(installed as f64),
                ts_ms: 0,
                unit: None,
            },
            metrics::MetricSample {
                key: "plugin.serverbox.memory.probe_ver".into(),
                labels: Vec::new(),
                value: metrics::MetricValue::Gauge(MEMORY_PROBE_VER),
                ts_ms: 0,
                unit: None,
            },
            metrics::MetricSample {
                key: "plugin.serverbox.memory.requires_root".into(),
                labels: Vec::new(),
                value: metrics::MetricValue::Gauge(if inv.requires_root && installed == 0 {
                    1.0
                } else {
                    0.0
                }),
                ts_ms: 0,
                unit: None,
            },
            metrics::MetricSample {
                key: "plugin.serverbox.memory.total_slots".into(),
                labels: Vec::new(),
                value: metrics::MetricValue::Gauge(
                    inv.effective_total_slots().unwrap_or(0) as f64,
                ),
                ts_ms: 0,
                unit: None,
            },
            metrics::MetricSample {
                key: "plugin.serverbox.memory.total_bytes".into(),
                labels: Vec::new(),
                value: metrics::MetricValue::Gauge(inv.total_installed_bytes() as f64),
                ts_ms: 0,
                unit: Some("B".into()),
            },
            metrics::MetricSample {
                key: "plugin.serverbox.memory.speed_mts".into(),
                labels: Vec::new(),
                value: metrics::MetricValue::Gauge(
                    inv.operating_speed_mts().unwrap_or(0) as f64,
                ),
                ts_ms: 0,
                unit: Some("MT/s".into()),
            },
            metrics::MetricSample {
                key: "plugin.serverbox.memory.summary".into(),
                labels: Vec::new(),
                value: metrics::MetricValue::State(
                    inv.compact_spec()
                        .map(|summary| truncate_utf8(&summary, 96))
                        .unwrap_or_default(),
                ),
                ts_ms: 0,
                unit: None,
            },
        ];
        metrics::publish(&samples)
    }

    fn has_unlocked_metrics() -> bool {
        metrics::query_latest("plugin.serverbox.memory.installed_count")
            .ok()
            .is_some_and(|existing| {
                existing.iter().any(|s| {
                    s.key == "plugin.serverbox.memory.installed_count"
                        && matches!(s.value, metrics::MetricValue::Gauge(v) if v >= 1.0)
                })
            })
    }

    fn payload_has_populated_inventory(payload: &Value) -> bool {
        payload
            .get("rawInventoryJson")
            .and_then(Value::as_str)
            .or_else(|| {
                payload
                    .get("state")
                    .and_then(|s| s.get("rawInventoryJson"))
                    .and_then(Value::as_str)
            })
            .and_then(|raw| serde_json::from_str::<MemoryInventory>(raw).ok())
            .is_some_and(|inv| inv.populated_count() > 0)
    }

    /// Publishes inventory metrics without clobbering previously unlocked root
    /// data when a subsequent non-root probe reports `requires_root`.
    fn publish_inventory_non_root(inv: &MemoryInventory) -> Result<(), Error> {
        if inv.populated_count() == 0 && inv.requires_root && has_unlocked_metrics() {
            return Ok(());
        }
        publish_inventory(inv)
    }

    impl api::Guest for MemoryPlugin {
        fn get_memory_hardware() -> Result<String, Error> {
            let inv = probe_live_non_root()?;
            let _ = publish_inventory_non_root(&inv);
            serde_json::to_string(&inv).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    impl ui::Guest for MemoryPlugin {
        fn spec() -> Result<String, Error> {
            build_spec(current_lang())
                .to_json()
                .map_err(|e| Error::Internal(e.to_string()))
        }

        fn action(action_id: String, payload_json: String) -> Result<String, Error> {
            let lang = current_lang();
            let payload: Value =
                serde_json::from_str(&payload_json).unwrap_or(Value::Object(Default::default()));
            let res = match action_id.as_str() {
                "init" => {
                    let inv = probe_live_non_root()?;
                    let _ = publish_inventory_non_root(&inv);
                    build_refresh_patch(&inv, lang)
                }
                "refresh" => {
                    let inv = probe_live_non_root()?;
                    let _ = publish_inventory_non_root(&inv);
                    // Preserve already-unlocked page state (and current locked prompt)
                    // when a manual non-root refresh hits DMI lock after root unlock.
                    if inv.populated_count() == 0
                        && inv.requires_root
                        && (payload_has_populated_inventory(&payload) || has_unlocked_metrics())
                    {
                        UiActionResult::new()
                    } else {
                        build_refresh_patch(&inv, lang)
                    }
                }
                "load_root" => match probe_live_root() {
                    Ok(inv) => {
                        let _ = publish_inventory(&inv);
                        let mut patch = build_refresh_patch(&inv, lang);
                        if inv.populated_count() == 0 {
                            patch = patch.toast(
                                UiTone::Info,
                                pick_zh_tw(
                                    lang,
                                    "No physical memory table reported by firmware.",
                                    "固件未提供物理内存表信息。",
                                    "韌體未提供實體記憶體表資訊。",
                                ),
                            );
                        }
                        patch
                    }
                    // Always re-throw Monitor sudo sentinel so Web Panel prompts
                    // for sudo password and retries automatically.
                    Err(Error::PermissionDenied(msg))
                        if sbm_plugin_sdk::is_monitor_sudo_denied(&msg) =>
                    {
                        return Err(Error::PermissionDenied(msg));
                    }
                    // User cancelled the sudo password prompt: leave the locked
                    // screen unchanged without showing an error toast.
                    Err(Error::Cancelled) => UiActionResult::new(),
                    Err(err) => {
                        let msg = match &err {
                            Error::InvalidArgument(m)
                            | Error::NotFound(m)
                            | Error::AlreadyExists(m)
                            | Error::PermissionDenied(m)
                            | Error::FailedPrecondition(m)
                            | Error::ResourceExhausted(m)
                            | Error::Unimplemented(m)
                            | Error::Unavailable(m)
                            | Error::Internal(m)
                                if !m.trim().is_empty() =>
                            {
                                m.clone()
                            }
                            Error::DeadlineExceeded => {
                                pick_zh_tw(lang, "Timed out", "执行超时", "執行逾時").to_string()
                            }
                            _ => pick_zh_tw(
                                lang,
                                "Failed to read memory hardware as root",
                                "以 root 读取内存硬件信息失败",
                                "以 root 讀取記憶體硬體資訊失敗",
                            )
                            .to_string(),
                        };
                        let mut res =
                            UiActionResult::new().toast(UiTone::Danger, truncate_utf8(&msg, 240));
                        if matches!(err, Error::PermissionDenied(_)) {
                            let locked_user = payload
                                .get("lockedUser")
                                .and_then(Value::as_str)
                                .or_else(|| {
                                    payload
                                        .get("state")
                                        .and_then(|s| s.get("lockedUser"))
                                        .and_then(Value::as_str)
                                });
                            res = res.set("lockedHint", dmi_access_hint(locked_user, lang));
                        }
                        res
                    }
                },
                "inspect_slot" => build_inspect_patch(&payload, lang),
                _ => UiActionResult::new(),
            };
            res.to_json().map_err(|e| Error::Internal(e.to_string()))
        }

        fn card() -> Result<String, Error> {
            let lang = current_lang();
            if let Ok(samples) = metrics::query_latest("plugin.serverbox.memory.") {
                let installed_sample = samples.iter().find_map(|s| {
                    if s.key == "plugin.serverbox.memory.installed_count"
                        && let metrics::MetricValue::Gauge(v) = s.value
                    {
                        Some((v.max(0.0).round() as usize, s.ts_ms))
                    } else {
                        None
                    }
                });
                if let Some((installed, batch_ts)) = installed_sample {
                    let mut total_slots: Option<u32> = None;
                    let mut total_bytes: u64 = 0;
                    let mut summary: Option<String> = None;
                    let mut requires_root = false;
                    let mut has_current_ver = false;
                    for s in &samples {
                        if s.ts_ms < batch_ts {
                            continue;
                        }
                        match (s.key.as_str(), &s.value) {
                            ("plugin.serverbox.memory.probe_ver", metrics::MetricValue::Gauge(v))
                                if v.is_finite() && *v >= MEMORY_PROBE_VER =>
                            {
                                has_current_ver = true;
                            }
                            ("plugin.serverbox.memory.total_slots", metrics::MetricValue::Gauge(v))
                                if v.is_finite() && *v > 0.0 =>
                            {
                                total_slots = Some(v.round() as u32);
                            }
                            ("plugin.serverbox.memory.total_bytes", metrics::MetricValue::Gauge(v))
                                if v.is_finite() && *v > 0.0 =>
                            {
                                total_bytes = v.round() as u64;
                            }
                            (
                                "plugin.serverbox.memory.requires_root",
                                metrics::MetricValue::Gauge(v),
                            ) if v.is_finite() => {
                                requires_root = *v >= 0.5;
                            }
                            ("plugin.serverbox.memory.summary", metrics::MetricValue::State(st))
                                if !st.is_empty() =>
                            {
                                summary = Some(st.clone());
                            }
                            _ => {}
                        }
                    }
                    // Only honor a cached empty non-root result when it was written
                    // by the current probe version (which includes WSL2 fallback).
                    if installed > 0 || requires_root || has_current_ver {
                        let node = build_card_node(
                            installed,
                            total_slots,
                            total_bytes,
                            summary.as_deref(),
                            requires_root,
                            lang,
                        );
                        return serde_json::to_string(&node)
                            .map_err(|e| Error::Internal(e.to_string()));
                    }
                }
            }

            // Never invoke root::exec inside card(); only run non-root probe.
            let Ok(inv) = probe_live_non_root() else {
                return serde_json::to_string(&UiNode::hidden())
                    .map_err(|e| Error::Internal(e.to_string()));
            };
            let _ = publish_inventory_non_root(&inv);
            let node = build_card_node(
                inv.populated_count(),
                inv.effective_total_slots(),
                inv.total_installed_bytes(),
                inv.compact_spec().as_deref(),
                inv.requires_root,
                lang,
            );
            serde_json::to_string(&node).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    impl probes::Guest for MemoryPlugin {
        fn spec() -> Result<Vec<probes::ProbeDef>, Error> {
            Ok(vec![
                probes::ProbeDef {
                    id: "memory-linux".into(),
                    os: vec![Os::Linux],
                    source: probes::ProbeSource::ExecCmd(model::LINUX_MEM_HW_CMD.into()),
                    tier: probes::ProbeTier::Slow,
                    priority: 70,
                    dedup_key: Some("linux:dmi-memory".into()),
                    requires_root: false,
                    timeout_ms: 8000,
                },
                probes::ProbeDef {
                    id: "memory-darwin".into(),
                    os: vec![Os::Darwin],
                    source: probes::ProbeSource::ExecCmd(model::DARWIN_MEM_HW_CMD.into()),
                    tier: probes::ProbeTier::Slow,
                    priority: 70,
                    dedup_key: Some("darwin:sp-memory".into()),
                    requires_root: false,
                    timeout_ms: 6000,
                },
                probes::ProbeDef {
                    id: "memory-win".into(),
                    os: vec![Os::Windows],
                    source: probes::ProbeSource::ExecCmd(model::WINDOWS_MEM_HW_CMD.into()),
                    tier: probes::ProbeTier::Slow,
                    priority: 70,
                    dedup_key: Some("windows:wmi-memory".into()),
                    requires_root: false,
                    timeout_ms: 8000,
                },
            ])
        }

        fn parse(results: Vec<probes::ProbeResult>) -> Result<(), Error> {
            for item in results {
                if let probes::ProbePayload::CmdOutput(out) = item.payload {
                    if out.status != 0 {
                        continue;
                    }
                    let stdout = String::from_utf8_lossy(&out.stdout);
                    let inv = model::parse_auto(&stdout);
                    return publish_inventory_non_root(&inv);
                }
            }
            Ok(())
        }
    }

    export!(MemoryPlugin);
}

#[cfg(test)]
mod tests {
    use super::*;
    use sbm_plugin_sdk::UiEffect;

    #[test]
    fn spec_roundtrips_and_card_handles_states() {
        let json_str = build_spec(Lang::En).to_json().expect("spec json");
        let parsed: Value = serde_json::from_str(&json_str).expect("valid json");
        assert_eq!(parsed["initAction"], "init");
        assert_eq!(parsed["refreshAction"], "refresh");

        // Hidden when no modules and not root-locked.
        assert_eq!(
            build_card_node(0, None, 0, None, false, Lang::En),
            UiNode::hidden()
        );
        // Visible lock badge when DMI exists but needs root.
        assert_ne!(
            build_card_node(0, None, 0, None, true, Lang::En),
            UiNode::hidden()
        );
        // Visible summary when populated.
        assert_ne!(
            build_card_node(
                2,
                Some(4),
                64 * 1024 * 1024 * 1024,
                Some("DDR5 · 4800 MT/s"),
                false,
                Lang::En
            ),
            UiNode::hidden()
        );
        assert!(build_spec(Lang::Zh).to_json().expect("zh").contains("内存条"));
        assert!(
            build_spec(Lang::ZhTw)
                .to_json()
                .expect("zh-tw")
                .contains("記憶體模組")
        );
        let en_hint = dmi_access_hint(Some("sbm"), Lang::En);
        assert!(en_hint.contains("sbm"));
        assert!(en_hint.contains(
            "chgrp <group> /sys/firmware/dmi/tables/DMI && chmod 0440 /sys/firmware/dmi/tables/DMI"
        ));
        assert!(
            !dmi_access_hint(Some("-R"), Lang::Zh)
                .contains("/sys/firmware/dmi/tables/DMI")
        );
        assert!(
            !dmi_access_hint(None, Lang::En)
                .contains("/sys/firmware/dmi/tables/DMI")
        );
    }

    #[test]
    fn refresh_and_inspect_slot_work_with_deduped_titles() {
        let inv = MemoryInventory {
            total_slots: Some(4),
            unified: false,
            max_capacity_bytes: Some(128 * 1024 * 1024 * 1024),
            ecc: Some("Multi-bit ECC".into()),
            slots: vec![
                MemorySlot {
                    id: "slot:0".into(),
                    locator: Some("DIMM_A1".into()),
                    populated: false,
                    ..MemorySlot::default()
                },
                MemorySlot {
                    id: "slot:1".into(),
                    locator: Some("DIMM_A2".into()),
                    bank_locator: Some("BANK 0".into()),
                    populated: true,
                    size_bytes: 32 * 1024 * 1024 * 1024,
                    manufacturer: Some("Samsung".into()),
                    part_number: Some("M323R4GA3BB0-CQKOL".into()),
                    mem_type: Some("DDR5".into()),
                    form_factor: Some("DIMM".into()),
                    speed_mts: Some(4800),
                    rated_speed_mts: Some(5600),
                    voltage_mv: Some(1100),
                },
                // VM module with only sizeBytes -> title must not repeat in subtitle.
                MemorySlot {
                    id: "slot:2".into(),
                    populated: true,
                    size_bytes: 16 * 1024 * 1024 * 1024,
                    ..MemorySlot::default()
                },
            ],
            requires_root: false,
            locked_user: None,
        };
        let refresh = build_refresh_patch(&inv, Lang::En);
        assert_eq!(refresh.patch["slotsValue"], "2 / 4");
        assert_eq!(refresh.patch["capacityValue"], "48 GiB");
        assert_eq!(refresh.patch["speedValue"], "4800 MT/s");
        let rows = refresh.patch["rows"].as_array().unwrap();
        assert_eq!(rows.len(), 4); // 3 slots + 1 synthesized empty slot (total=4)
        assert_eq!(rows[0]["status"], "empty");
        assert_eq!(rows[1]["title"], "Samsung · M323R4GA3BB0-CQKOL");
        assert_eq!(rows[2]["title"], "16 GiB");
        assert_eq!(rows[2]["subtitle"], "");

        let inspect = build_inspect_patch(
            &json!({
                "id": "slot:1",
                "rawInventoryJson": refresh.patch["rawInventoryJson"],
            }),
            Lang::En,
        );
        assert_eq!(inspect.patch["sheetTitle"], "Samsung · M323R4GA3BB0-CQKOL");
        assert!(
            inspect
                .effects
                .iter()
                .any(|e| matches!(e, UiEffect::OpenSheet { sheet, .. } if sheet == "slot_detail"))
        );

        let empty_inspect = build_inspect_patch(
            &json!({
                "id": "empty:4",
                "rawInventoryJson": refresh.patch["rawInventoryJson"],
            }),
            Lang::En,
        );
        assert_eq!(empty_inspect.patch["sheetTitle"], "Empty Slot #4");
        assert!(
            empty_inspect
                .effects
                .iter()
                .any(|e| matches!(e, UiEffect::OpenSheet { sheet, .. } if sheet == "slot_detail"))
        );

        // macOS `ecc_enabled` ("ECC") maps to "Enabled" so badge != title ("ECC"),
        // and explicit `unified: true` renders "Unified" for slot count.
        let mac_inv = MemoryInventory {
            unified: true,
            ecc: Some("ECC".into()),
            slots: vec![MemorySlot {
                id: "slot:0".into(),
                populated: true,
                size_bytes: 64 * 1024 * 1024 * 1024,
                manufacturer: Some("Micron".into()),
                mem_type: Some("LPDDR5".into()),
                ..MemorySlot::default()
            }],
            ..MemoryInventory::default()
        };
        let mac_refresh = build_refresh_patch(&mac_inv, Lang::En);
        assert_eq!(mac_refresh.patch["slotsValue"], "Unified");
        let mac_inspect = build_inspect_patch(
            &json!({
                "id": "slot:0",
                "rawInventoryJson": mac_refresh.patch["rawInventoryJson"],
            }),
            Lang::En,
        );
        let facts = mac_inspect.patch["sheetFacts"].as_array().unwrap();
        assert!(facts.iter().any(|f| f["k"] == "ECC" && f["v"] == "Enabled"));

        // Unknown slot count without unified flag (e.g. Windows WMI `arrays: []`)
        // shows installed count instead of mislabeling DIMMs as "Unified".
        let unknown_total_inv = MemoryInventory {
            total_slots: None,
            unified: false,
            slots: vec![MemorySlot {
                id: "slot:0".into(),
                populated: true,
                size_bytes: 16 * 1024 * 1024 * 1024,
                ..MemorySlot::default()
            }],
            ..MemoryInventory::default()
        };
        let unknown_refresh = build_refresh_patch(&unknown_total_inv, Lang::En);
        assert_eq!(unknown_refresh.patch["slotsValue"], "1");
    }
}
