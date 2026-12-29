//! Physical memory inventory parsers (SMBIOS Type 16/17 binary tables,
//! `dmidecode -t 16,17`, macOS `system_profiler SPMemoryDataType -json`,
//! and Windows `Win32_PhysicalMemory` / `Win32_PhysicalMemoryArray` JSON).

use base64::Engine;
use serde_json::Value;

use crate::SystemType;
use crate::types::{MemoryHardware, MemoryModule};

/// Marker emitted by the Linux SSH extended command when raw SMBIOS DMI bytes
/// are base64-encoded from `/sys/firmware/dmi/tables/DMI`.
pub const DMI_B64_MARKER: &str = "__SBM_DMI_B64__";

/// Upper bound on decoded SMBIOS DMI table size (256 KiB). Real host tables are
/// typically 2–32 KiB; capping protects the parser against malformed input.
const MAX_SMBIOS_BYTES: usize = 256 * 1024;

/// Upper bound on memory modules/slots accepted from a single host.
const MAX_MEMORY_SLOTS: u32 = 512;

/// Entry point for status-script `memHw` segment parsing across platforms.
pub fn parse_mem_hw(system: SystemType, raw: &str) -> Option<MemoryHardware> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    match system {
        SystemType::Linux => {
            if let Some((_, rest)) = trimmed.split_once(DMI_B64_MARKER) {
                let compact: String = rest.chars().filter(|c| !c.is_ascii_whitespace()).collect();
                if compact.is_empty() || compact.len() > (MAX_SMBIOS_BYTES * 4 / 3) + 4 {
                    return None;
                }
                let bytes = base64::engine::general_purpose::STANDARD
                    .decode(compact.as_bytes())
                    .ok()?;
                return parse_smbios_memory(&bytes);
            }
            parse_dmidecode_memory(trimmed)
        }
        SystemType::Bsd => {
            if trimmed.starts_with('{') {
                parse_macos_memory_hw(trimmed)
            } else {
                parse_dmidecode_memory(trimmed)
            }
        }
        SystemType::Windows => parse_windows_memory_hw(trimmed),
    }
}

/// Parses raw SMBIOS structure table bytes (e.g. Linux
/// `/sys/firmware/dmi/tables/DMI` or Windows `GetSystemFirmwareTable('RSMB')`
/// payload after its 8-byte header) for Type 16 (Physical Memory Array) and
/// Type 17 (Memory Device) records.
pub fn parse_smbios_memory(bytes: &[u8]) -> Option<MemoryHardware> {
    if bytes.len() < 4 || bytes.len() > MAX_SMBIOS_BYTES {
        return None;
    }

    let mut system_array_handles: Vec<u16> = Vec::new();
    let mut non_system_array_handles: Vec<u16> = Vec::new();
    let mut array_total_slots: u32 = 0;

    // Defer filtering by array handle until the full table is scanned because
    // some firmware emits Type 17 before Type 16.
    struct RawDimm {
        array_handle: u16,
        module: Option<MemoryModule>,
    }
    let mut dimms: Vec<RawDimm> = Vec::new();

    let mut off = 0usize;
    while off + 4 <= bytes.len() {
        let stype = bytes[off];
        let slen = bytes[off + 1] as usize;
        let handle = u16::from_le_bytes([bytes[off + 2], bytes[off + 3]]);
        if slen < 4 || off + slen > bytes.len() {
            break;
        }
        let formatted = &bytes[off..off + slen];

        // Collect NUL-terminated strings after the formatted section until the
        // terminating double-NUL.
        let mut strings: Vec<&str> = Vec::new();
        let mut p = off + slen;
        if p >= bytes.len() {
            break;
        }
        if bytes[p] == 0 {
            if p + 1 >= bytes.len() || bytes[p + 1] != 0 {
                break;
            }
            p += 2;
        } else {
            let mut terminated = false;
            while p < bytes.len() {
                if bytes[p] == 0 {
                    p += 1;
                    terminated = true;
                    break;
                }
                let start = p;
                while p < bytes.len() && bytes[p] != 0 {
                    p += 1;
                }
                if p >= bytes.len() {
                    break;
                }
                let s = std::str::from_utf8(&bytes[start..p]).unwrap_or("");
                strings.push(s);
                p += 1; // skip string NUL
            }
            if !terminated {
                break;
            }
        }
        off = p;

        // Type 127: End-of-Table.
        if stype == 127 {
            break;
        }

        // Type 16: Physical Memory Array.
        if stype == 16 && slen >= 0x0F {
            let array_use = formatted[0x05];
            let num_devices = u16::from_le_bytes([formatted[0x0D], formatted[0x0E]]) as u32;
            // 0x03 = System Memory; ignore flash/ROM/video/cache arrays.
            if array_use == 0x03 {
                system_array_handles.push(handle);
                array_total_slots = array_total_slots.saturating_add(num_devices);
            } else {
                non_system_array_handles.push(handle);
            }
            continue;
        }

        // Type 17: Memory Device.
        if stype == 17 && slen >= 0x15 {
            let array_handle = u16::from_le_bytes([formatted[0x04], formatted[0x05]]);
            let size_raw = u16::from_le_bytes([formatted[0x0C], formatted[0x0D]]);
            let size_bytes = if size_raw == 0 || size_raw == 0xFFFF {
                0
            } else if size_raw == 0x7FFF {
                if slen >= 0x20 {
                    let ext_mib = u32::from_le_bytes([
                        formatted[0x1C],
                        formatted[0x1D],
                        formatted[0x1E],
                        formatted[0x1F],
                    ]) & 0x7FFF_FFFF;
                    (ext_mib as u64).saturating_mul(1024 * 1024)
                } else {
                    0
                }
            } else if (size_raw & 0x8000) != 0 {
                ((size_raw & 0x7FFF) as u64).saturating_mul(1024)
            } else {
                (size_raw as u64).saturating_mul(1024 * 1024)
            };

            let module = if size_bytes > 0 {
                let dev_loc = dmi_string(&strings, formatted[0x10]).and_then(clean_locator);
                let bank_loc = dmi_string(&strings, formatted[0x11]).and_then(clean_locator);
                let locator = dev_loc.or(bank_loc);

                let mem_type = smbios_memory_type_name(formatted[0x12]).map(str::to_string);

                let rated_speed = if slen >= 0x17 {
                    let raw = u16::from_le_bytes([formatted[0x15], formatted[0x16]]);
                    if raw == 0xFFFF {
                        if slen >= 0x58 {
                            let ext = u32::from_le_bytes([
                                formatted[0x54],
                                formatted[0x55],
                                formatted[0x56],
                                formatted[0x57],
                            ]) & 0x7FFF_FFFF;
                            clean_speed(ext)
                        } else {
                            None
                        }
                    } else {
                        clean_speed(raw as u32)
                    }
                } else {
                    None
                };

                let configured_speed = if slen >= 0x22 {
                    let raw = u16::from_le_bytes([formatted[0x20], formatted[0x21]]);
                    if raw == 0xFFFF {
                        if slen >= 0x5C {
                            let ext = u32::from_le_bytes([
                                formatted[0x58],
                                formatted[0x59],
                                formatted[0x5A],
                                formatted[0x5B],
                            ]) & 0x7FFF_FFFF;
                            clean_speed(ext)
                        } else {
                            None
                        }
                    } else {
                        clean_speed(raw as u32)
                    }
                } else {
                    None
                };

                let manufacturer = if slen >= 0x18 {
                    dmi_string(&strings, formatted[0x17]).and_then(normalize_manufacturer)
                } else {
                    None
                };
                let part_number = if slen >= 0x1B {
                    dmi_string(&strings, formatted[0x1A]).and_then(clean_field)
                } else {
                    None
                };

                Some(MemoryModule {
                    locator,
                    manufacturer,
                    part_number,
                    mem_type,
                    size_bytes,
                    speed_mts: configured_speed.or(rated_speed),
                })
            } else {
                None
            };

            dimms.push(RawDimm {
                array_handle,
                module,
            });
            if dimms.len() >= MAX_MEMORY_SLOTS as usize {
                break;
            }
        }
    }

    let has_system_arrays = !system_array_handles.is_empty();
    let mut modules = Vec::new();
    let mut counted_slots: u32 = 0;

    for dimm in dimms {
        let belongs = if has_system_arrays {
            system_array_handles.contains(&dimm.array_handle)
        } else {
            !non_system_array_handles.contains(&dimm.array_handle)
        };
        if !belongs {
            continue;
        }
        counted_slots = counted_slots.saturating_add(1);
        if let Some(m) = dimm.module {
            modules.push(m);
        }
    }

    finalize_hw(
        if array_total_slots > 0 {
            Some(array_total_slots)
        } else if counted_slots > 0 {
            Some(counted_slots)
        } else {
            None
        },
        modules,
    )
}

/// Parses `dmidecode -t 16,17` text output (Linux / FreeBSD).
pub fn parse_dmidecode_memory(raw: &str) -> Option<MemoryHardware> {
    let mut system_handles: Vec<String> = Vec::new();
    let mut non_system_handles: Vec<String> = Vec::new();
    let mut array_total_slots: u32 = 0;

    struct RawBlock {
        array_handle: Option<String>,
        module: Option<MemoryModule>,
    }
    let mut dimms: Vec<RawBlock> = Vec::new();

    // Split into DMI sections starting at `Handle 0x...`.
    let mut sections: Vec<(Option<&str>, Vec<&str>)> = Vec::new();
    let mut current_handle: Option<&str> = None;
    let mut current_lines: Vec<&str> = Vec::new();
    for line in raw.lines() {
        let t = line.trim_end();
        if let Some(rest) = t.strip_prefix("Handle ") {
            if !current_lines.is_empty() {
                sections.push((current_handle, std::mem::take(&mut current_lines)));
            }
            current_handle = rest.split(',').next().map(str::trim);
        } else {
            current_lines.push(t);
        }
    }
    if !current_lines.is_empty() {
        sections.push((current_handle, current_lines));
    }

    for (handle, lines) in sections {
        let title = lines
            .iter()
            .map(|l| l.trim())
            .find(|l| !l.is_empty())
            .unwrap_or("");
        if title == "Physical Memory Array" {
            let mut is_system = true;
            let mut devices: u32 = 0;
            for line in &lines {
                if let Some((k, v)) = split_kv(line) {
                    match k {
                        "Use" => is_system = v.eq_ignore_ascii_case("System Memory"),
                        "Number Of Devices" => {
                            if let Ok(n) = v.parse::<u32>() {
                                devices = n;
                            }
                        }
                        _ => {}
                    }
                }
            }
            if let Some(h) = handle {
                if is_system {
                    system_handles.push(h.to_ascii_lowercase());
                } else {
                    non_system_handles.push(h.to_ascii_lowercase());
                }
            }
            if is_system {
                array_total_slots = array_total_slots.saturating_add(devices);
            }
        } else if title == "Memory Device" {
            let mut array_handle: Option<String> = None;
            let mut size_bytes: u64 = 0;
            let mut locator: Option<String> = None;
            let mut bank_locator: Option<String> = None;
            let mut mem_type: Option<String> = None;
            let mut manufacturer: Option<String> = None;
            let mut part_number: Option<String> = None;
            let mut speed: Option<u32> = None;
            let mut configured_speed: Option<u32> = None;

            for line in &lines {
                if let Some((k, v)) = split_kv(line) {
                    match k {
                        "Array Handle" => array_handle = Some(v.to_ascii_lowercase()),
                        "Size" => size_bytes = parse_size_bytes(v).unwrap_or(0),
                        "Locator" => locator = clean_locator(v),
                        "Bank Locator" => bank_locator = clean_locator(v),
                        "Type" => mem_type = clean_mem_type(v),
                        "Manufacturer" => manufacturer = normalize_manufacturer(v),
                        "Part Number" => part_number = clean_field(v),
                        "Speed" => speed = parse_speed_mts(v),
                        "Configured Memory Speed" | "Configured Clock Speed" => {
                            configured_speed = parse_speed_mts(v);
                        }
                        _ => {}
                    }
                }
            }

            let module = if size_bytes > 0 {
                Some(MemoryModule {
                    locator: locator.or(bank_locator),
                    manufacturer,
                    part_number,
                    mem_type,
                    size_bytes,
                    speed_mts: configured_speed.or(speed),
                })
            } else {
                None
            };
            dimms.push(RawBlock {
                array_handle,
                module,
            });
            if dimms.len() >= MAX_MEMORY_SLOTS as usize {
                break;
            }
        }
    }

    let has_system_arrays = !system_handles.is_empty();
    let mut modules = Vec::new();
    let mut counted_slots: u32 = 0;
    for d in dimms {
        let belongs = match (&d.array_handle, has_system_arrays) {
            (Some(h), true) => system_handles.contains(h),
            (Some(h), false) => !non_system_handles.contains(h),
            (None, _) => true,
        };
        if !belongs {
            continue;
        }
        counted_slots = counted_slots.saturating_add(1);
        if let Some(m) = d.module {
            modules.push(m);
        }
    }

    finalize_hw(
        if array_total_slots > 0 {
            Some(array_total_slots)
        } else if counted_slots > 0 {
            Some(counted_slots)
        } else {
            None
        },
        modules,
    )
}

/// Parses macOS `system_profiler SPMemoryDataType -json` output.
///
/// Handles both Apple Silicon unified memory (single top-level entry with
/// `SPMemoryDataType: "64 GB"`, no `_items`) and Intel Macs (`_items` array of
/// DIMM slots including `"Empty"` slots).
pub fn parse_macos_memory_hw(raw: &str) -> Option<MemoryHardware> {
    let root: Value = serde_json::from_str(raw).ok()?;
    let entries = root.get("SPMemoryDataType")?.as_array()?;

    let mut total_slots: u32 = 0;
    let mut has_slot_array = false;
    let mut modules = Vec::new();

    for entry in entries {
        if let Some(items) = entry.get("_items").and_then(Value::as_array) {
            has_slot_array = true;
            for item in items {
                total_slots = total_slots.saturating_add(1);
                if total_slots > MAX_MEMORY_SLOTS {
                    break;
                }
                let size_str = item.get("dimm_size").and_then(Value::as_str).unwrap_or("");
                let Some(size_bytes) = parse_size_bytes(size_str) else {
                    continue;
                };
                if size_bytes == 0 {
                    continue;
                }
                modules.push(MemoryModule {
                    locator: item
                        .get("_name")
                        .and_then(Value::as_str)
                        .and_then(clean_locator),
                    manufacturer: item
                        .get("dimm_manufacturer")
                        .and_then(Value::as_str)
                        .and_then(normalize_manufacturer),
                    part_number: item
                        .get("dimm_part_number")
                        .and_then(Value::as_str)
                        .and_then(clean_field),
                    mem_type: item
                        .get("dimm_type")
                        .and_then(Value::as_str)
                        .and_then(clean_mem_type),
                    size_bytes,
                    speed_mts: item
                        .get("dimm_speed")
                        .and_then(Value::as_str)
                        .and_then(parse_speed_mts),
                });
            }
            continue;
        }

        // Apple Silicon unified memory format.
        if modules.len() >= MAX_MEMORY_SLOTS as usize {
            break;
        }
        let size_str = entry
            .get("SPMemoryDataType")
            .or_else(|| entry.get("dimm_size"))
            .and_then(Value::as_str)
            .unwrap_or("");
        let Some(size_bytes) = parse_size_bytes(size_str) else {
            continue;
        };
        if size_bytes == 0 {
            continue;
        }
        modules.push(MemoryModule {
            locator: entry
                .get("_name")
                .and_then(Value::as_str)
                .and_then(clean_locator),
            manufacturer: entry
                .get("dimm_manufacturer")
                .and_then(Value::as_str)
                .and_then(normalize_manufacturer),
            part_number: entry
                .get("dimm_part_number")
                .and_then(Value::as_str)
                .and_then(clean_field),
            mem_type: entry
                .get("dimm_type")
                .and_then(Value::as_str)
                .and_then(clean_mem_type),
            size_bytes,
            speed_mts: entry
                .get("dimm_speed")
                .and_then(Value::as_str)
                .and_then(parse_speed_mts),
        });
    }

    finalize_hw(
        if has_slot_array && total_slots > 0 {
            Some(total_slots)
        } else {
            None
        },
        modules,
    )
}

/// Parses Windows PowerShell JSON emitted by the `MEM_HW` extended command:
/// `{"slots":[4],"modules":[{"DeviceLocator":...,"Capacity":...}]}`.
pub fn parse_windows_memory_hw(raw: &str) -> Option<MemoryHardware> {
    let root: Value = serde_json::from_str(raw).ok()?;

    let total_slots = match root.get("slots") {
        Some(Value::Array(arr)) => {
            let sum: u32 = arr
                .iter()
                .filter_map(Value::as_u64)
                .map(|v| v.min(MAX_MEMORY_SLOTS as u64) as u32)
                .fold(0u32, u32::saturating_add);
            (sum > 0).then_some(sum)
        }
        Some(Value::Number(n)) => n
            .as_u64()
            .filter(|&v| v > 0)
            .map(|v| v.min(MAX_MEMORY_SLOTS as u64) as u32),
        _ => None,
    };

    let raw_modules: Vec<&Value> = match root.get("modules") {
        Some(Value::Array(arr)) => arr.iter().collect(),
        Some(obj @ Value::Object(_)) => vec![obj],
        _ => Vec::new(),
    };

    let mut modules = Vec::new();
    for item in raw_modules.into_iter().take(MAX_MEMORY_SLOTS as usize) {
        let size_bytes = item
            .get("Capacity")
            .and_then(|v| {
                v.as_u64()
                    .or_else(|| v.as_str().and_then(|s| s.trim().parse::<u64>().ok()))
            })
            .unwrap_or(0);
        if size_bytes == 0 {
            continue;
        }
        let dev_loc = item
            .get("DeviceLocator")
            .and_then(Value::as_str)
            .and_then(clean_locator);
        let bank_loc = item
            .get("BankLabel")
            .and_then(Value::as_str)
            .and_then(clean_locator);
        let smbios_type = item
            .get("SMBIOSMemoryType")
            .and_then(Value::as_u64)
            .and_then(|c| u8::try_from(c).ok())
            .and_then(smbios_memory_type_name);
        let legacy_type = item
            .get("MemoryType")
            .and_then(Value::as_u64)
            .and_then(wmi_legacy_memory_type_name);
        let configured = item
            .get("ConfiguredClockSpeed")
            .and_then(Value::as_u64)
            .and_then(|v| u32::try_from(v).ok())
            .and_then(clean_speed);
        let rated = item
            .get("Speed")
            .and_then(Value::as_u64)
            .and_then(|v| u32::try_from(v).ok())
            .and_then(clean_speed);

        modules.push(MemoryModule {
            locator: dev_loc.or(bank_loc),
            manufacturer: item
                .get("Manufacturer")
                .and_then(Value::as_str)
                .and_then(normalize_manufacturer),
            part_number: item
                .get("PartNumber")
                .and_then(Value::as_str)
                .and_then(clean_field),
            mem_type: smbios_type.or(legacy_type).map(str::to_string),
            size_bytes,
            speed_mts: configured.or(rated),
        });
    }

    finalize_hw(total_slots, modules)
}

fn finalize_hw(total_slots: Option<u32>, modules: Vec<MemoryModule>) -> Option<MemoryHardware> {
    if modules.is_empty() {
        return None;
    }
    let total_slots = total_slots
        .filter(|&s| s > 0)
        .map(|s| s.min(MAX_MEMORY_SLOTS).max(modules.len() as u32));
    Some(MemoryHardware {
        total_slots,
        modules,
    })
}

fn dmi_string<'a>(strings: &[&'a str], idx: u8) -> Option<&'a str> {
    if idx == 0 {
        return None;
    }
    strings.get((idx - 1) as usize).copied()
}

fn split_kv(line: &str) -> Option<(&str, &str)> {
    let trimmed = line.trim();
    let (k, v) = trimmed.split_once(':')?;
    Some((k.trim(), v.trim()))
}

fn parse_size_bytes(raw: &str) -> Option<u64> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }
    let lower = s.to_ascii_lowercase();
    if matches!(
        lower.as_str(),
        "no module installed" | "not installed" | "empty" | "unknown" | "none"
    ) {
        return None;
    }
    let mut parts = s.split_whitespace();
    let num_str = parts.next()?;
    let val: f64 = num_str.parse().ok()?;
    if !val.is_finite() || val <= 0.0 {
        return None;
    }
    let unit = parts.next().unwrap_or("").to_ascii_lowercase();
    let mul: f64 = match unit.as_str() {
        "tb" | "tib" => 1024.0 * 1024.0 * 1024.0 * 1024.0,
        "gb" | "gib" => 1024.0 * 1024.0 * 1024.0,
        "mb" | "mib" => 1024.0 * 1024.0,
        "kb" | "kib" => 1024.0,
        "b" | "bytes" | "" => 1.0,
        _ => return None,
    };
    let bytes = val * mul;
    if !bytes.is_finite() || bytes <= 0.0 || bytes >= (i64::MAX as f64) {
        return None;
    }
    Some(bytes.round() as u64)
}

fn parse_speed_mts(raw: &str) -> Option<u32> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }
    let first = s.split_whitespace().next()?;
    let val: u32 = first.parse().ok()?;
    clean_speed(val)
}

fn clean_speed(v: u32) -> Option<u32> {
    // 0xFFFF (65535) is the SMBIOS "unknown / use extended speed" sentinel and
    // is sometimes forwarded verbatim by WMI.
    if v == u16::MAX as u32 {
        return None;
    }
    // Plausible memory speed range: 100 MT/s (SDRAM) through 100_000 MT/s.
    (100..=100_000).contains(&v).then_some(v)
}

fn is_placeholder(s: &str) -> bool {
    let lower = s.trim().to_ascii_lowercase();
    if lower.is_empty() {
        return true;
    }
    if matches!(
        lower.as_str(),
        "unknown"
            | "not specified"
            | "none"
            | "no dimm"
            | "no module installed"
            | "not installed"
            | "empty"
            | "[empty]"
            | "n/a"
            | "na"
            | "not available"
            | "not applicable"
            | "to be filled by o.e.m."
            | "default string"
            | "undefined"
            | "invalid"
            | "null"
            | "other"
            | "ram"
            | "<out of spec>"
            | "out of spec"
            | "dimm_vendor"
            | "sernum"
            | "partnum"
            | "manufacturer"
            | "assettag"
    ) {
        return true;
    }
    if lower.starts_with("manufacturer0")
        || lower.starts_with("partnum0")
        || lower.starts_with("array1_partnumber")
        || lower.starts_with("dimm_manufacturer")
    {
        return true;
    }
    // Purely repeated 0/f placeholder hex strings like `0000`, `00000000`, `FFFF`.
    let stripped = lower.strip_prefix("0x").unwrap_or(&lower);
    !stripped.is_empty()
        && (stripped.bytes().all(|b| b == b'0') || stripped.bytes().all(|b| b == b'f'))
}

fn clean_field(raw: &str) -> Option<String> {
    let s = raw.trim();
    if is_placeholder(s) {
        None
    } else {
        Some(s.to_string())
    }
}

fn clean_locator(raw: &str) -> Option<String> {
    let s = raw.trim();
    if is_placeholder(s) || s.eq_ignore_ascii_case("not specified") {
        None
    } else {
        Some(s.to_string())
    }
}

fn clean_mem_type(raw: &str) -> Option<String> {
    let s = raw.trim();
    if is_placeholder(s) || s.eq_ignore_ascii_case("dram") {
        return None;
    }
    Some(s.to_string())
}

fn normalize_manufacturer(raw: &str) -> Option<String> {
    let s = raw.trim();
    if is_placeholder(s) {
        return None;
    }
    if let Some(jedec) = decode_jedec_manufacturer(s) {
        return Some(jedec.to_string());
    }
    let lower = s.to_ascii_lowercase();
    if lower.contains("sk hynix") || lower == "hynix" || lower.starts_with("hyundai electronics") {
        return Some("SK Hynix".to_string());
    }
    if lower.contains("samsung") {
        return Some("Samsung".to_string());
    }
    if lower.contains("micron") {
        return Some("Micron".to_string());
    }
    if lower.contains("crucial") {
        return Some("Crucial".to_string());
    }
    if lower.contains("kingston") {
        return Some("Kingston".to_string());
    }
    if lower.contains("corsair") {
        return Some("Corsair".to_string());
    }
    if lower.contains("g.skill") || lower == "gskill" {
        return Some("G.Skill".to_string());
    }
    if lower.contains("a-data") || lower == "adata" {
        return Some("ADATA".to_string());
    }
    if lower.contains("nanya") {
        return Some("Nanya".to_string());
    }
    if lower.contains("elpida") {
        return Some("Elpida".to_string());
    }
    if lower.contains("transcend") {
        return Some("Transcend".to_string());
    }
    if lower.contains("apacer") {
        return Some("Apacer".to_string());
    }
    if lower.contains("innodisk") {
        return Some("Innodisk".to_string());
    }
    if lower.contains("patriot") {
        return Some("Patriot".to_string());
    }
    if lower.contains("team group") || lower == "teamgroup" {
        return Some("Team Group".to_string());
    }
    Some(s.to_string())
}

/// Decodes common JEDEC JEP106 manufacturer codes appearing in SMBIOS/macOS
/// (e.g. `0x80AD`, `80AD`, `80CE000080CE`, `0x04CD`).
fn decode_jedec_manufacturer(raw: &str) -> Option<&'static str> {
    let trimmed = raw.trim();
    let hex = trimmed
        .strip_prefix("0x")
        .or_else(|| trimmed.strip_prefix("0X"))
        .unwrap_or(trimmed);
    if hex.len() < 4 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    // Extract the leading 4-hex-digit (2-byte) JEDEC code (bank + id).
    let code = u16::from_str_radix(&hex[..4], 16).ok()?;
    // Strip odd-parity high bits on both bytes for tolerant matching.
    let bank = ((code >> 8) & 0x7F) as u8;
    let id = (code & 0x7F) as u8;
    match (bank, id) {
        (0x00, 0x2C) => Some("Micron"),    // 0x802C
        (0x00, 0x2D) => Some("SK Hynix"),  // 0x80AD
        (0x00, 0x4E) => Some("Samsung"),   // 0x80CE
        (0x00, 0x01) => Some("AMD"),       // 0x0001
        (0x00, 0x09) => Some("Intel"),     // 0x8089
        (0x01, 0x18) => Some("Kingston"),  // 0x0198
        (0x01, 0x7A) => Some("Apacer"),    // 0x017A
        (0x01, 0x4F) => Some("Transcend"), // 0x014F
        (0x02, 0x1E) => Some("Corsair"),   // 0x029E
        (0x02, 0x7E) => Some("Elpida"),    // 0x02FE
        (0x03, 0x0B) => Some("Nanya"),     // 0x030B / 0x830B
        (0x04, 0x4B) => Some("ADATA"),     // 0x04CB
        (0x04, 0x4D) => Some("G.Skill"),   // 0x04CD
        (0x04, 0x6F) => Some("Team Group"), // 0x04EF
        (0x05, 0x02) => Some("Patriot"),   // 0x8502
        (0x05, 0x1B) => Some("Crucial"),   // 0x859B
        (0x05, 0x51) => Some("Qimonda"),   // 0x8551
        (0x06, 0x71) => Some("Innodisk"),  // 0x86F1
        (0x08, 0x18) => Some("Klevv"),     // 0x0898 / 0x8898 (Essencore)
        _ => None,
    }
}

/// DMTF SMBIOS Table 77 (`Memory Device — Type`).
fn smbios_memory_type_name(code: u8) -> Option<&'static str> {
    match code {
        0x0F => Some("SDRAM"),
        0x12 => Some("DDR"),
        0x13 => Some("DDR2"),
        0x14 => Some("DDR2 FB-DIMM"),
        0x18 => Some("DDR3"),
        0x1A => Some("DDR4"),
        0x1B => Some("LPDDR"),
        0x1C => Some("LPDDR2"),
        0x1D => Some("LPDDR3"),
        0x1E => Some("LPDDR4"),
        0x20 => Some("HBM"),
        0x21 => Some("HBM2"),
        0x22 => Some("DDR5"),
        0x23 => Some("LPDDR5"),
        0x24 => Some("HBM3"),
        0x25 => Some("MRDIMM"),
        _ => None,
    }
}

/// Legacy Win32 `Win32_PhysicalMemory.MemoryType` fallback when
/// `SMBIOSMemoryType` is 0 or absent.
fn wmi_legacy_memory_type_name(code: u64) -> Option<&'static str> {
    match code {
        17 => Some("SDRAM"),
        20 => Some("DDR"),
        21 => Some("DDR2"),
        22 => Some("DDR2 FB-DIMM"),
        24 => Some("DDR3"),
        26 => Some("DDR4"),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn push_smbios_struct(buf: &mut Vec<u8>, formatted: &[u8], strings: &[&str]) {
        buf.extend_from_slice(formatted);
        if strings.is_empty() {
            buf.extend_from_slice(&[0, 0]);
        } else {
            for s in strings {
                buf.extend_from_slice(s.as_bytes());
                buf.push(0);
            }
            buf.push(0);
        }
    }

    fn make_type16(handle: u16, array_use: u8, num_devices: u16) -> Vec<u8> {
        let mut f = vec![0u8; 0x17];
        f[0] = 16;
        f[1] = f.len() as u8;
        f[2..4].copy_from_slice(&handle.to_le_bytes());
        f[0x04] = 0x03; // System Board
        f[0x05] = array_use;
        f[0x0D..0x0F].copy_from_slice(&num_devices.to_le_bytes());
        f
    }

    #[allow(clippy::too_many_arguments)]
    fn make_type17(
        handle: u16,
        array_handle: u16,
        size_raw: u16,
        ext_size_mib: u32,
        dev_loc_idx: u8,
        bank_loc_idx: u8,
        mem_type: u8,
        speed: u16,
        mfg_idx: u8,
        part_idx: u8,
        configured_speed: u16,
    ) -> Vec<u8> {
        let mut f = vec![0u8; 0x28];
        f[0] = 17;
        f[1] = f.len() as u8;
        f[2..4].copy_from_slice(&handle.to_le_bytes());
        f[0x04..0x06].copy_from_slice(&array_handle.to_le_bytes());
        f[0x0C..0x0E].copy_from_slice(&size_raw.to_le_bytes());
        f[0x10] = dev_loc_idx;
        f[0x11] = bank_loc_idx;
        f[0x12] = mem_type;
        f[0x15..0x17].copy_from_slice(&speed.to_le_bytes());
        f[0x17] = mfg_idx;
        f[0x1A] = part_idx;
        f[0x1C..0x20].copy_from_slice(&ext_size_mib.to_le_bytes());
        f[0x20..0x22].copy_from_slice(&configured_speed.to_le_bytes());
        f
    }

    #[test]
    fn smbios_binary_parses_populated_empty_and_extended_size() {
        let mut table = Vec::new();
        // System Memory Array: 4 slots.
        push_smbios_struct(&mut table, &make_type16(0x0010, 0x03, 4), &[]);
        // Non-system array (Flash): 1 slot — must be ignored.
        push_smbios_struct(&mut table, &make_type16(0x0020, 0x05, 1), &[]);
        // Slot 1: Empty.
        push_smbios_struct(
            &mut table,
            &make_type17(0x0011, 0x0010, 0, 0, 1, 2, 0x02, 0, 0, 0, 0),
            &["DIMM_A1", "BANK 0"],
        );
        // Slot 2: 32 GiB Extended Size (0x7FFF -> 32768 MiB), DDR5, 5600 rated / 4800 configured, JEDEC Samsung.
        push_smbios_struct(
            &mut table,
            &make_type17(0x0012, 0x0010, 0x7FFF, 32768, 1, 2, 0x22, 5600, 3, 4, 4800),
            &["DIMM_A2", "BANK 0", "0x80CE", "M323R4GA3BB0-CQKOL"],
        );
        // Slot 3: 16 GiB standard size, DDR5, placeholder part number,
        // and 0xFFFF unknown configured speed on a short (<0x5C) SMBIOS record
        // must fall back to rated speed 4800 rather than 65535 MT/s.
        push_smbios_struct(
            &mut table,
            &make_type17(0x0013, 0x0010, 16384, 0, 1, 2, 0x22, 4800, 3, 4, 0xFFFF),
            &["DIMM_B2", "BANK 1", "SK Hynix", "Not Specified"],
        );
        // Non-system flash module — must be skipped.
        push_smbios_struct(
            &mut table,
            &make_type17(0x0021, 0x0020, 64, 0, 1, 0, 0x0F, 0, 0, 0, 0),
            &["FLASH0"],
        );
        // End-of-table.
        push_smbios_struct(&mut table, &[127, 4, 0xFF, 0xFF], &[]);

        let hw = parse_smbios_memory(&table).expect("parsed");
        assert_eq!(hw.total_slots, Some(4));
        assert_eq!(hw.modules.len(), 2);
        assert_eq!(hw.modules[0].locator.as_deref(), Some("DIMM_A2"));
        assert_eq!(hw.modules[0].manufacturer.as_deref(), Some("Samsung"));
        assert_eq!(
            hw.modules[0].part_number.as_deref(),
            Some("M323R4GA3BB0-CQKOL")
        );
        assert_eq!(hw.modules[0].mem_type.as_deref(), Some("DDR5"));
        assert_eq!(hw.modules[0].size_bytes, 32 * 1024 * 1024 * 1024);
        assert_eq!(hw.modules[0].speed_mts, Some(4800));

        assert_eq!(hw.modules[1].locator.as_deref(), Some("DIMM_B2"));
        assert_eq!(hw.modules[1].manufacturer.as_deref(), Some("SK Hynix"));
        assert_eq!(hw.modules[1].part_number, None);
        assert_eq!(hw.modules[1].size_bytes, 16 * 1024 * 1024 * 1024);
        assert_eq!(hw.modules[1].speed_mts, Some(4800));

        // Verify base64 dispatch path.
        let b64 = format!(
            "{DMI_B64_MARKER}\n{}\n",
            base64::engine::general_purpose::STANDARD.encode(&table)
        );
        assert_eq!(parse_mem_hw(SystemType::Linux, &b64), Some(hw));
    }

    #[test]
    fn smbios_rejects_truncated_and_empty_tables() {
        assert_eq!(parse_smbios_memory(&[]), None);
        assert_eq!(parse_smbios_memory(&[17, 2, 0, 0]), None);
        assert_eq!(parse_smbios_memory(&[17, 250, 0, 0, 0, 0]), None);
    }

    #[test]
    fn smbios_memory_type_table_matches_spec_for_hbm3_and_mrdimm() {
        assert_eq!(smbios_memory_type_name(0x24), Some("HBM3"));
        assert_eq!(smbios_memory_type_name(0x25), Some("MRDIMM"));
    }

    #[test]
    fn dmidecode_parses_linux_slots_and_filters_placeholders() {
        let raw = r#"# dmidecode 3.5
Getting SMBIOS data from sysfs.
SMBIOS 3.3.0 present.

Handle 0x001A, DMI type 16, 23 bytes
Physical Memory Array
	Location: System Board Or Motherboard
	Use: System Memory
	Error Correction Type: None
	Maximum Capacity: 128 GB
	Number Of Devices: 4

Handle 0x001B, DMI type 17, 92 bytes
Memory Device
	Array Handle: 0x001A
	Size: No Module Installed
	Locator: ChannelA-DIMM0
	Type: Unknown
	Speed: Unknown
	Manufacturer: Not Specified
	Part Number: Not Specified

Handle 0x001C, DMI type 17, 92 bytes
Memory Device
	Array Handle: 0x001A
	Size: 32 GB
	Locator: ChannelA-DIMM1
	Bank Locator: BANK 0
	Type: DDR4
	Speed: 3200 MT/s
	Manufacturer: Crucial Technology
	Part Number: CT32G4DFD832A.C16FF
	Configured Memory Speed: 2933 MT/s

Handle 0x001D, DMI type 17, 92 bytes
Memory Device
	Array Handle: 0x001A
	Size: 32768 MB
	Locator: ChannelB-DIMM1
	Type: DDR4
	Speed: 3200 MT/s
	Manufacturer: 0x859B
	Part Number: To Be Filled By O.E.M.
	Configured Memory Speed: Unknown
"#;

        let hw = parse_mem_hw(SystemType::Linux, raw).expect("parsed");
        assert_eq!(hw.total_slots, Some(4));
        assert_eq!(hw.modules.len(), 2);
        assert_eq!(hw.modules[0].locator.as_deref(), Some("ChannelA-DIMM1"));
        assert_eq!(hw.modules[0].manufacturer.as_deref(), Some("Crucial"));
        assert_eq!(
            hw.modules[0].part_number.as_deref(),
            Some("CT32G4DFD832A.C16FF")
        );
        assert_eq!(hw.modules[0].mem_type.as_deref(), Some("DDR4"));
        assert_eq!(hw.modules[0].size_bytes, 32 * 1024 * 1024 * 1024);
        assert_eq!(hw.modules[0].speed_mts, Some(2933));

        assert_eq!(hw.modules[1].manufacturer.as_deref(), Some("Crucial"));
        assert_eq!(hw.modules[1].part_number, None);
        assert_eq!(hw.modules[1].speed_mts, Some(3200));
    }

    #[test]
    fn macos_parses_apple_silicon_and_intel_slots() {
        let apple_silicon = r#"{
  "SPMemoryDataType" : [
    {
      "dimm_manufacturer" : "Micron",
      "dimm_type" : "LPDDR5",
      "SPMemoryDataType" : "64 GB"
    }
  ]
}"#;
        let hw = parse_mem_hw(SystemType::Bsd, apple_silicon).expect("parsed");
        assert_eq!(hw.total_slots, None);
        assert_eq!(hw.modules.len(), 1);
        assert_eq!(hw.modules[0].manufacturer.as_deref(), Some("Micron"));
        assert_eq!(hw.modules[0].mem_type.as_deref(), Some("LPDDR5"));
        assert_eq!(hw.modules[0].size_bytes, 64 * 1024 * 1024 * 1024);

        let intel_mac = r#"{
  "SPMemoryDataType": [
    {
      "_items": [
        {
          "_name": "BANK 0/DIMM0",
          "dimm_manufacturer": "0x80AD",
          "dimm_part_number": "HMA82GS6CJR8N-VK",
          "dimm_size": "16 GB",
          "dimm_speed": "2667 MHz",
          "dimm_status": "ok",
          "dimm_type": "DDR4"
        },
        {
          "_name": "BANK 1/DIMM0",
          "dimm_size": "Empty",
          "dimm_status": "empty"
        }
      ]
    }
  ]
}"#;
        let hw = parse_mem_hw(SystemType::Bsd, intel_mac).expect("parsed");
        assert_eq!(hw.total_slots, Some(2));
        assert_eq!(hw.modules.len(), 1);
        assert_eq!(hw.modules[0].locator.as_deref(), Some("BANK 0/DIMM0"));
        assert_eq!(hw.modules[0].manufacturer.as_deref(), Some("SK Hynix"));
        assert_eq!(hw.modules[0].speed_mts, Some(2667));
        assert_eq!(hw.modules[0].size_bytes, 16 * 1024 * 1024 * 1024);
    }

    #[test]
    fn windows_parses_wmi_json() {
        let raw = r#"{
  "slots": [4],
  "modules": [
    {
      "DeviceLocator": "DIMM_A2",
      "BankLabel": "BANK 0",
      "Manufacturer": "G.Skill",
      "PartNumber": "F5-6000J3038F16G",
      "Capacity": 17179869184,
      "ConfiguredClockSpeed": 6000,
      "Speed": 4800,
      "SMBIOSMemoryType": 34,
      "MemoryType": 0
    },
    {
      "DeviceLocator": "DIMM_B2",
      "BankLabel": "BANK 1",
      "Manufacturer": "04CD",
      "PartNumber": "F5-6000J3038F16G",
      "Capacity": 17179869184,
      "ConfiguredClockSpeed": 6000,
      "Speed": 4800,
      "SMBIOSMemoryType": 34,
      "MemoryType": 0
    }
  ]
}"#;
        let hw = parse_mem_hw(SystemType::Windows, raw).expect("parsed");
        assert_eq!(hw.total_slots, Some(4));
        assert_eq!(hw.modules.len(), 2);
        assert_eq!(hw.modules[0].manufacturer.as_deref(), Some("G.Skill"));
        assert_eq!(hw.modules[1].manufacturer.as_deref(), Some("G.Skill"));
        assert_eq!(hw.modules[0].mem_type.as_deref(), Some("DDR5"));
        assert_eq!(hw.modules[0].speed_mts, Some(6000));
        assert_eq!(hw.modules[0].size_bytes, 16 * 1024 * 1024 * 1024);
    }
}
