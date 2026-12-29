//! Pure physical memory inventory parsers across Linux/BSD (SMBIOS Type 16/17
//! binary tables & `dmidecode -t 16,17`), macOS (`system_profiler
//! SPMemoryDataType -json`), and Windows (`Win32_PhysicalMemoryArray` &
//! `Win32_PhysicalMemory`).
//!
//! Zero host crate dependencies, zero `regex`, and zero external `base64`
//! crate so `plugins/Cargo.lock` stays untouched for existing signed plugins.

use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Marker emitted when raw SMBIOS DMI bytes are base64-encoded from sysfs.
pub const DMI_B64_MARKER: &str = "__SBM_DMI_B64__";

/// Marker emitted when DMI/dmidecode exists on the host but cannot be read
/// without root privileges.
pub const DMI_LOCKED_MARKER: &str = "__SBM_DMI_LOCKED__";

/// Upper bound on decoded SMBIOS DMI table size (256 KiB).
const MAX_SMBIOS_BYTES: usize = 256 * 1024;

/// Upper bound on memory slots/modules accepted from a single host.
const MAX_MEMORY_SLOTS: u32 = 512;

/// Upper bound on a single cleaned metadata string (bytes).
const MAX_META_BYTES: usize = 128;

/// Upper bound on plausible system max memory capacity (1 PiB).
const MAX_PLAUSIBLE_CAPACITY_BYTES: u64 = 1u64 << 50;

macro_rules! ps_mem_hw_expr {
    () => {
        r#"@{arrays=@(Get-CimInstance Win32_PhysicalMemoryArray -ErrorAction SilentlyContinue | Select-Object Use,MemoryDevices,MaxCapacity,MaxCapacityEx,MemoryErrorCorrection);modules=@(Get-CimInstance Win32_PhysicalMemory -ErrorAction SilentlyContinue | Select-Object DeviceLocator,BankLabel,Manufacturer,PartNumber,Capacity,ConfiguredClockSpeed,Speed,SMBIOSMemoryType,MemoryType,FormFactor,ConfiguredVoltage)} | ConvertTo-Json -Depth 3 -Compress"#
    };
}

macro_rules! wsl_ps_mem_hw_branch {
    () => {
        concat!(
            r#"elif grep -qx enabled /proc/sys/fs/binfmt_misc/WSLInterop /proc/sys/fs/binfmt_misc/WSLInterop-late 2>/dev/null || command -v powershell.exe >/dev/null 2>&1 || command -v pwsh.exe >/dev/null 2>&1; then _ps=$(command -v powershell.exe 2>/dev/null || command -v pwsh.exe 2>/dev/null || true); for _d in /mnt/c /c; do [ -n "$_ps" ] || [ ! -x "$_d/Windows/System32/WindowsPowerShell/v1.0/powershell.exe" ] || _ps="$_d/Windows/System32/WindowsPowerShell/v1.0/powershell.exe"; done; if [ -n "$_ps" ]; then _pc='"#,
            ps_mem_hw_expr!(),
            r#"'; _rw(){ "$_ps" -NoProfile -NonInteractive -InputFormat None -Command "$_pc" </dev/null 2>/dev/null; }; if [ ! -S "${WSL_INTEROP:-}" ] && [ -d /run/WSL ]; then _ws=$(ls -dt /run/WSL/*_interop 2>/dev/null | head -n 1); [ -S "$_ws" ] && WSL_INTEROP="$_ws" && export WSL_INTEROP; fi; _pw=$(_rw); _rc=$?; if [ "$_rc" -ne 0 ] && [ -d /run/WSL ]; then for _ws in $(ls -dt /run/WSL/*_interop 2>/dev/null | head -n 3); do [ -S "$_ws" ] && [ "$_ws" != "${WSL_INTEROP:-}" ] || continue; if _pw=$(WSL_INTEROP="$_ws"; export WSL_INTEROP; _rw); then _rc=0; break; fi; done; fi; if [ "$_rc" -eq 0 ]; then [ -z "$_pw" ] || printf '%s\n' "$_pw"; else exit "$_rc"; fi; fi"#,
        )
    };
}

/// Non-root Linux probe (never invokes `sudo` so unprivileged hosts never emit
/// auth failure emails; emits `DMI_LOCKED_MARKER` only when running non-root
/// and `/sys/firmware/dmi/tables/DMI` exists, avoiding false positives on ARM
/// SBCs / containers; falls back to Windows `powershell.exe` on WSL2 even when
/// Windows directories or `WSL_INTEROP` are absent or stale in systemd's env).
pub const LINUX_MEM_HW_CMD: &str = concat!(
    r#"(PATH="$PATH:/usr/sbin:/sbin"; if [ -r /sys/firmware/dmi/tables/DMI ] && command -v base64 >/dev/null 2>&1 && b64=$(dd if=/sys/firmware/dmi/tables/DMI bs=1024 count=256 2>/dev/null | base64 2>/dev/null) && [ -n "$b64" ]; then printf '__SBM_DMI_B64__\n%s\n' "$b64"; elif out=$(dmidecode -t 16,17 2>/dev/null) && [ -n "$out" ]; then printf '%s\n' "$out"; elif [ "$(id -u)" != 0 ] && [ -e /sys/firmware/dmi/tables/DMI ]; then printf '__SBM_DMI_LOCKED__:%s\n' "$(id -un 2>/dev/null || true)"; "#,
    wsl_ps_mem_hw_branch!(),
    r#"; fi)"#,
);

/// Privileged Linux/BSD probe invoked only via `root::exec` on explicit user
/// action from the Memory plugin detail page.
pub const LINUX_ROOT_MEM_HW_CMD: &str = r#"PATH="$PATH:/usr/sbin:/sbin:/usr/local/sbin"; if [ -r /sys/firmware/dmi/tables/DMI ] && command -v base64 >/dev/null 2>&1 && b64=$(dd if=/sys/firmware/dmi/tables/DMI bs=1024 count=256 2>/dev/null | base64 2>/dev/null) && [ -n "$b64" ]; then printf '__SBM_DMI_B64__\n%s\n' "$b64"; elif command -v dmidecode >/dev/null 2>&1; then dmidecode -t 16,17 2>/dev/null || true; fi"#;

/// macOS probe (works without root on both Apple Silicon and Intel Macs).
pub const DARWIN_MEM_HW_CMD: &str =
    "system_profiler SPMemoryDataType -json 2>/dev/null || true";

/// Windows PowerShell probe (works without Administrator privileges; avoids `$`
/// tokens so it succeeds under both `cmd.exe` and PowerShell/pwsh OpenSSH shells).
pub const WINDOWS_MEM_HW_CMD: &str = concat!(
    r#"powershell -NoProfile -NonInteractive -InputFormat None -Command ""#,
    ps_mem_hw_expr!(),
    r#"""#,
);

/// Single-RTT non-root POSIX probe supporting macOS, Linux/BSD, and WSL/Windows.
pub const LIVE_POSIX_MEM_HW_CMD: &str = concat!(
    r#"(PATH="$PATH:/usr/sbin:/sbin:/usr/local/sbin"; if [ "$(uname)" = "Darwin" ]; then system_profiler SPMemoryDataType -json 2>/dev/null || true; elif [ -r /sys/firmware/dmi/tables/DMI ] && command -v base64 >/dev/null 2>&1 && b64=$(dd if=/sys/firmware/dmi/tables/DMI bs=1024 count=256 2>/dev/null | base64 2>/dev/null) && [ -n "$b64" ]; then printf '__SBM_DMI_B64__\n%s\n' "$b64"; elif out=$(dmidecode -t 16,17 2>/dev/null) && [ -n "$out" ]; then printf '%s\n' "$out"; elif [ "$(id -u)" != 0 ] && [ -e /sys/firmware/dmi/tables/DMI ]; then printf '__SBM_DMI_LOCKED__:%s\n' "$(id -un 2>/dev/null || true)"; elif [ "$(id -u)" != 0 ] && [ "$(uname)" != "Linux" ] && [ -e /dev/mem ] && command -v dmidecode >/dev/null 2>&1; then printf '__SBM_DMI_LOCKED__\n'; "#,
    wsl_ps_mem_hw_branch!(),
    r#"; fi)"#,
);

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MemorySlot {
    pub id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub locator: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bank_locator: Option<String>,
    pub populated: bool,
    pub size_bytes: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub manufacturer: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub part_number: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mem_type: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub form_factor: Option<String>,
    /// Operating/configured speed in MT/s (falling back to rated speed).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub speed_mts: Option<u32>,
    /// Rated maximum speed in MT/s when distinct from `speed_mts`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rated_speed_mts: Option<u32>,
    /// Configured voltage in millivolts (e.g. `1100` for 1.10 V).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub voltage_mv: Option<u32>,
}

fn is_false(b: &bool) -> bool {
    !*b
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MemoryInventory {
    /// Total physical DIMM slots reported by the host, when applicable.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub total_slots: Option<u32>,
    /// True only when the host explicitly reports unified/on-package memory
    /// (e.g. Apple Silicon `SPMemoryDataType` without a DIMM `_items` array).
    #[serde(default, skip_serializing_if = "is_false")]
    pub unified: bool,
    /// Maximum supported memory capacity across system memory arrays (bytes).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub max_capacity_bytes: Option<u64>,
    /// Error correction capability (e.g. `Multi-bit ECC`, `Single-bit ECC`, `None`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ecc: Option<String>,
    /// All known slots (populated and empty) or unified memory packages.
    pub slots: Vec<MemorySlot>,
    /// True when DMI/dmidecode is present on the host but requires root.
    #[serde(default)]
    pub requires_root: bool,
    /// Optional non-root OS username reported alongside `DMI_LOCKED_MARKER`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub locked_user: Option<String>,
}

impl MemoryInventory {
    pub fn populated_count(&self) -> usize {
        self.slots.iter().filter(|s| s.populated).count()
    }

    pub fn effective_total_slots(&self) -> Option<u32> {
        let installed = self.populated_count() as u32;
        self.total_slots
            .filter(|&t| t > 0)
            .map(|t| t.max(installed).min(MAX_MEMORY_SLOTS))
    }

    pub fn empty_count(&self) -> u32 {
        match self.effective_total_slots() {
            Some(total) => total.saturating_sub(self.populated_count() as u32),
            None => self.slots.iter().filter(|s| !s.populated).count() as u32,
        }
    }

    pub fn total_installed_bytes(&self) -> u64 {
        self.slots
            .iter()
            .filter(|s| s.populated)
            .fold(0u64, |acc, s| acc.saturating_add(s.size_bytes))
    }

    /// Common memory type if all populated modules agree (e.g. `DDR5`).
    pub fn common_type(&self) -> Option<&str> {
        let mut iter = self
            .slots
            .iter()
            .filter(|s| s.populated)
            .filter_map(|s| s.mem_type.as_deref());
        let first = iter.next()?;
        if iter.all(|t| t == first) {
            Some(first)
        } else {
            None
        }
    }

    /// Operating speed summary: exact speed if uniform, otherwise the minimum
    /// operating speed (or single reported speed).
    pub fn operating_speed_mts(&self) -> Option<u32> {
        self.slots
            .iter()
            .filter(|s| s.populated)
            .filter_map(|s| s.speed_mts)
            .min()
    }

    pub fn has_mixed_speeds(&self) -> bool {
        let mut speeds = self
            .slots
            .iter()
            .filter(|s| s.populated)
            .filter_map(|s| s.speed_mts);
        let Some(first) = speeds.next() else {
            return false;
        };
        speeds.any(|s| s != first)
    }

    /// Short hardware tag for cards/headers (e.g. `DDR5 · 4800 MT/s`, `LPDDR5`).
    pub fn compact_spec(&self) -> Option<String> {
        let mut parts = Vec::new();
        if let Some(ty) = self.common_type() {
            parts.push(ty.to_string());
        }
        if let Some(speed) = self.operating_speed_mts() {
            if self.has_mixed_speeds() {
                let max = self
                    .slots
                    .iter()
                    .filter(|s| s.populated)
                    .filter_map(|s| s.speed_mts)
                    .max()
                    .unwrap_or(speed);
                parts.push(format!("{speed}–{max} MT/s"));
            } else {
                parts.push(format!("{speed} MT/s"));
            }
        }
        if let Some(ecc) = self.ecc.as_deref()
            && !ecc.eq_ignore_ascii_case("None")
        {
            parts.push(ecc.to_string());
        }
        if parts.is_empty() {
            None
        } else {
            Some(parts.join(" · "))
        }
    }
}

/// Parses stdout from any of the probe commands (`LINUX_MEM_HW_CMD`,
/// `LINUX_ROOT_MEM_HW_CMD`, `DARWIN_MEM_HW_CMD`, `WINDOWS_MEM_HW_CMD`,
/// `LIVE_POSIX_MEM_HW_CMD`).
pub fn parse_auto(raw: &str) -> MemoryInventory {
    let trimmed = raw.trim_start_matches('\u{FEFF}').trim();
    if trimmed.is_empty() {
        return MemoryInventory::default();
    }
    if trimmed == DMI_LOCKED_MARKER {
        return MemoryInventory {
            requires_root: true,
            ..MemoryInventory::default()
        };
    }
    if let Some(rest) = trimmed.strip_prefix(DMI_LOCKED_MARKER)
        && let Some(user_raw) = rest.strip_prefix(':')
    {
        return MemoryInventory {
            requires_root: true,
            locked_user: sanitize_username(user_raw),
            ..MemoryInventory::default()
        };
    }
    if let Some((_, rest)) = trimmed.split_once(DMI_B64_MARKER) {
        if let Some(bytes) = decode_base64_bounded(rest, MAX_SMBIOS_BYTES)
            && let Some(inv) = parse_smbios_memory(&bytes)
        {
            return inv;
        }
        return MemoryInventory::default();
    }
    if trimmed.starts_with('{') {
        if trimmed.contains("SPMemoryDataType") {
            return parse_macos_memory_hw(trimmed).unwrap_or_default();
        }
        return parse_windows_memory_hw(trimmed).unwrap_or_default();
    }
    parse_dmidecode_memory(trimmed).unwrap_or_default()
}

/// Parses raw SMBIOS structure table bytes (Type 16 & Type 17).
pub fn parse_smbios_memory(bytes: &[u8]) -> Option<MemoryInventory> {
    if bytes.len() < 4 || bytes.len() > MAX_SMBIOS_BYTES {
        return None;
    }

    let mut system_array_handles: Vec<u16> = Vec::new();
    let mut non_system_array_handles: Vec<u16> = Vec::new();
    let mut array_total_slots: u32 = 0;
    let mut max_capacity_bytes: u64 = 0;
    let mut ecc: Option<String> = None;

    struct RawDimm {
        array_handle: u16,
        slot: MemorySlot,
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
                p += 1;
            }
            if !terminated {
                break;
            }
        }
        off = p;

        if stype == 127 {
            break;
        }

        // Type 16: Physical Memory Array.
        if stype == 16 && slen >= 0x0F {
            let array_use = formatted[0x05];
            let ecc_code = formatted[0x06];
            let max_cap_kib = u32::from_le_bytes([
                formatted[0x07],
                formatted[0x08],
                formatted[0x09],
                formatted[0x0A],
            ]);
            let num_devices = u16::from_le_bytes([formatted[0x0D], formatted[0x0E]]) as u32;
            let cap_bytes = if max_cap_kib == 0x8000_0000 {
                if slen >= 0x17 {
                    let ext = u64::from_le_bytes([
                        formatted[0x0F],
                        formatted[0x10],
                        formatted[0x11],
                        formatted[0x12],
                        formatted[0x13],
                        formatted[0x14],
                        formatted[0x15],
                        formatted[0x16],
                    ]);
                    clean_max_capacity(ext).unwrap_or(0)
                } else {
                    0
                }
            } else if max_cap_kib == u32::MAX {
                0
            } else {
                clean_max_capacity((max_cap_kib as u64).saturating_mul(1024)).unwrap_or(0)
            };

            if array_use == 0x03 {
                system_array_handles.push(handle);
                if let Some(d) = clean_slot_count(num_devices) {
                    array_total_slots = array_total_slots.saturating_add(d);
                }
                max_capacity_bytes = max_capacity_bytes.saturating_add(cap_bytes);
                if ecc.is_none()
                    && let Some(label) = smbios_ecc_name(ecc_code)
                {
                    ecc = Some(label.to_string());
                }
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

            let locator = dmi_string(&strings, formatted[0x10]).and_then(clean_locator);
            let bank_locator = dmi_string(&strings, formatted[0x11]).and_then(clean_locator);
            let form_factor = smbios_form_factor_name(formatted[0x0E]).map(str::to_string);
            let mem_type = smbios_memory_type_name(formatted[0x12]).map(str::to_string);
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
            // DSP0134 Table 75: `size_raw == 0xFFFF` means installed with unknown size;
            // `0x0000` means no module installed.
            let unknown_size_installed = size_raw == 0xFFFF;

            let slot = if size_bytes > 0 || unknown_size_installed {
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

                let voltage_mv = if slen >= 0x28 {
                    let mv = u16::from_le_bytes([formatted[0x26], formatted[0x27]]) as u32;
                    clean_voltage_mv(mv)
                } else {
                    None
                };
                let speed_mts = configured_speed.or(rated_speed);
                let distinct_rated = rated_speed.filter(|&r| Some(r) != speed_mts);

                MemorySlot {
                    id: String::new(),
                    locator,
                    bank_locator,
                    populated: true,
                    size_bytes,
                    manufacturer,
                    part_number,
                    mem_type,
                    form_factor,
                    speed_mts,
                    rated_speed_mts: distinct_rated,
                    voltage_mv,
                }
            } else {
                MemorySlot {
                    id: String::new(),
                    locator,
                    bank_locator,
                    populated: false,
                    size_bytes: 0,
                    form_factor,
                    ..MemorySlot::default()
                }
            };

            dimms.push(RawDimm { array_handle, slot });
            if dimms.len() >= MAX_MEMORY_SLOTS as usize {
                break;
            }
        }
    }

    let has_system_arrays = !system_array_handles.is_empty();
    let mut slots = Vec::new();
    for dimm in dimms {
        let belongs = if has_system_arrays {
            system_array_handles.contains(&dimm.array_handle)
        } else {
            !non_system_array_handles.contains(&dimm.array_handle)
        };
        if belongs {
            slots.push(dimm.slot);
        }
    }

    finalize_inventory(
        if array_total_slots > 0 {
            Some(array_total_slots)
        } else if !slots.is_empty() {
            Some(slots.len() as u32)
        } else {
            None
        },
        (max_capacity_bytes > 0).then_some(max_capacity_bytes),
        ecc,
        slots,
    )
}

/// Parses `dmidecode -t 16,17` text output.
pub fn parse_dmidecode_memory(raw: &str) -> Option<MemoryInventory> {
    let mut system_handles: Vec<String> = Vec::new();
    let mut non_system_handles: Vec<String> = Vec::new();
    let mut array_total_slots: u32 = 0;
    let mut max_capacity_bytes: u64 = 0;
    let mut ecc: Option<String> = None;

    struct RawBlock {
        array_handle: Option<String>,
        slot: MemorySlot,
    }
    let mut dimms: Vec<RawBlock> = Vec::new();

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
            let mut cap: u64 = 0;
            let mut array_ecc: Option<String> = None;
            for line in &lines {
                if let Some((k, v)) = split_kv(line) {
                    match k {
                        "Use" => is_system = v.eq_ignore_ascii_case("System Memory"),
                        "Number Of Devices" => {
                            if let Ok(n) = v.parse::<u32>()
                                && let Some(valid) = clean_slot_count(n)
                            {
                                devices = valid;
                            }
                        }
                        "Maximum Capacity" => {
                            cap = parse_size_bytes(v).and_then(clean_max_capacity).unwrap_or(0);
                        }
                        "Error Correction Type" => array_ecc = clean_ecc_text(v),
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
                max_capacity_bytes = max_capacity_bytes.saturating_add(cap);
                if ecc.is_none() {
                    ecc = array_ecc;
                }
            }
        } else if title == "Memory Device" {
            let mut array_handle: Option<String> = None;
            let mut size_bytes: u64 = 0;
            let mut unknown_size_installed = false;
            let mut locator: Option<String> = None;
            let mut bank_locator: Option<String> = None;
            let mut form_factor: Option<String> = None;
            let mut mem_type: Option<String> = None;
            let mut manufacturer: Option<String> = None;
            let mut part_number: Option<String> = None;
            let mut speed: Option<u32> = None;
            let mut configured_speed: Option<u32> = None;
            let mut voltage_mv: Option<u32> = None;

            for line in &lines {
                if let Some((k, v)) = split_kv(line) {
                    match k {
                        "Array Handle" => array_handle = Some(v.to_ascii_lowercase()),
                        "Size" => {
                            if v.eq_ignore_ascii_case("Unknown") {
                                unknown_size_installed = true;
                                size_bytes = 0;
                            } else {
                                unknown_size_installed = false;
                                size_bytes = parse_size_bytes(v).unwrap_or(0);
                            }
                        }
                        "Locator" => locator = clean_locator(v),
                        "Bank Locator" => bank_locator = clean_locator(v),
                        "Form Factor" => form_factor = clean_field(v),
                        "Type" => mem_type = clean_mem_type(v),
                        "Manufacturer" => manufacturer = normalize_manufacturer(v),
                        "Part Number" => part_number = clean_field(v),
                        "Speed" => speed = parse_speed_mts(v),
                        "Configured Memory Speed" | "Configured Clock Speed" => {
                            configured_speed = parse_speed_mts(v);
                        }
                        "Configured Voltage" => voltage_mv = parse_voltage_mv(v),
                        _ => {}
                    }
                }
            }

            let speed_mts = configured_speed.or(speed);
            let distinct_rated = speed.filter(|&r| Some(r) != speed_mts);
            let slot = if size_bytes > 0 || unknown_size_installed {
                MemorySlot {
                    id: String::new(),
                    locator,
                    bank_locator,
                    populated: true,
                    size_bytes,
                    manufacturer,
                    part_number,
                    mem_type,
                    form_factor,
                    speed_mts,
                    rated_speed_mts: distinct_rated,
                    voltage_mv,
                }
            } else {
                MemorySlot {
                    id: String::new(),
                    locator,
                    bank_locator,
                    populated: false,
                    size_bytes: 0,
                    form_factor,
                    ..MemorySlot::default()
                }
            };
            dimms.push(RawBlock { array_handle, slot });
            if dimms.len() >= MAX_MEMORY_SLOTS as usize {
                break;
            }
        }
    }

    let has_system_arrays = !system_handles.is_empty();
    let mut slots = Vec::new();
    for d in dimms {
        let belongs = match (&d.array_handle, has_system_arrays) {
            (Some(h), true) => system_handles.contains(h),
            (Some(h), false) => !non_system_handles.contains(h),
            (None, _) => true,
        };
        if belongs {
            slots.push(d.slot);
        }
    }

    finalize_inventory(
        if array_total_slots > 0 {
            Some(array_total_slots)
        } else if !slots.is_empty() {
            Some(slots.len() as u32)
        } else {
            None
        },
        (max_capacity_bytes > 0).then_some(max_capacity_bytes),
        ecc,
        slots,
    )
}

/// Parses macOS `system_profiler SPMemoryDataType -json` output.
pub fn parse_macos_memory_hw(raw: &str) -> Option<MemoryInventory> {
    let root: Value = serde_json::from_str(raw).ok()?;
    let entries = root.get("SPMemoryDataType")?.as_array()?;

    let mut total_slots: u32 = 0;
    let mut has_slot_array = false;
    let mut ecc: Option<String> = None;
    let mut slots = Vec::new();

    for entry in entries {
        if ecc.is_none()
            && let Some(e) = entry.get("global_ecc_state").and_then(Value::as_str)
        {
            if e.eq_ignore_ascii_case("ecc_enabled") {
                ecc = Some("ECC".to_string());
            } else if e.eq_ignore_ascii_case("ecc_disabled") {
                ecc = Some("None".to_string());
            }
        }
        if let Some(items) = entry.get("_items").and_then(Value::as_array) {
            has_slot_array = true;
            for item in items {
                if total_slots >= MAX_MEMORY_SLOTS {
                    break;
                }
                total_slots = total_slots.saturating_add(1);
                let locator = item
                    .get("_name")
                    .and_then(Value::as_str)
                    .and_then(clean_locator);
                let size_str = item.get("dimm_size").and_then(Value::as_str).unwrap_or("");
                let size_bytes = parse_size_bytes(size_str).unwrap_or(0);
                if size_bytes == 0 {
                    slots.push(MemorySlot {
                        id: String::new(),
                        locator,
                        populated: false,
                        size_bytes: 0,
                        ..MemorySlot::default()
                    });
                    continue;
                }
                slots.push(MemorySlot {
                    id: String::new(),
                    locator,
                    populated: true,
                    size_bytes,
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
                    speed_mts: item
                        .get("dimm_speed")
                        .and_then(Value::as_str)
                        .and_then(parse_speed_mts),
                    ..MemorySlot::default()
                });
            }
            continue;
        }

        if slots.len() >= MAX_MEMORY_SLOTS as usize {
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
        slots.push(MemorySlot {
            id: String::new(),
            locator: entry
                .get("_name")
                .and_then(Value::as_str)
                .and_then(clean_locator),
            populated: true,
            size_bytes,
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
            speed_mts: entry
                .get("dimm_speed")
                .and_then(Value::as_str)
                .and_then(parse_speed_mts),
            ..MemorySlot::default()
        });
    }

    let mut inv = finalize_inventory(
        if has_slot_array && total_slots > 0 {
            Some(total_slots)
        } else {
            None
        },
        None,
        ecc,
        slots,
    )?;
    inv.unified = !has_slot_array;
    Some(inv)
}

/// Parses Windows PowerShell JSON emitted by `WINDOWS_MEM_HW_CMD`.
pub fn parse_windows_memory_hw(raw: &str) -> Option<MemoryInventory> {
    let root: Value = serde_json::from_str(raw).ok()?;

    let raw_arrays: Vec<&Value> = match root.get("arrays") {
        Some(Value::Array(arr)) => arr.iter().collect(),
        Some(obj @ Value::Object(_)) => vec![obj],
        _ => Vec::new(),
    };
    let mut total_slots: u32 = 0;
    let mut max_capacity_bytes: u64 = 0;
    let mut ecc: Option<String> = None;

    for arr in raw_arrays {
        // SMBIOS/CIM Use == 3 is System Memory; ignore Flash/Video/Cache arrays.
        if let Some(use_code) = arr.get("Use").and_then(Value::as_u64)
            && use_code != 3
        {
            continue;
        }
        if let Some(d) = arr
            .get("MemoryDevices")
            .and_then(Value::as_u64)
            .and_then(|v| u32::try_from(v).ok())
            .and_then(clean_slot_count)
        {
            total_slots = total_slots.saturating_add(d);
        }
        let cap_ex = arr.get("MaxCapacityEx").and_then(Value::as_u64).unwrap_or(0);
        let cap_kib = arr.get("MaxCapacity").and_then(Value::as_u64).unwrap_or(0);
        let bytes = if cap_ex > 0 {
            clean_max_capacity(cap_ex.saturating_mul(1024)).unwrap_or(0)
        } else if cap_kib == 0x8000_0000 || cap_kib >= u32::MAX as u64 {
            0
        } else {
            clean_max_capacity(cap_kib.saturating_mul(1024)).unwrap_or(0)
        };
        max_capacity_bytes = max_capacity_bytes.saturating_add(bytes);
        if ecc.is_none()
            && let Some(code) = arr
                .get("MemoryErrorCorrection")
                .and_then(Value::as_u64)
                .and_then(|c| u8::try_from(c).ok())
            && let Some(label) = smbios_ecc_name(code)
        {
            ecc = Some(label.to_string());
        }
    }

    let raw_modules: Vec<&Value> = match root.get("modules") {
        Some(Value::Array(arr)) => arr.iter().collect(),
        Some(obj @ Value::Object(_)) => vec![obj],
        _ => Vec::new(),
    };

    let mut slots = Vec::new();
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
        let locator = item
            .get("DeviceLocator")
            .and_then(Value::as_str)
            .and_then(clean_locator);
        let bank_locator = item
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
        let form_factor = item
            .get("FormFactor")
            .and_then(Value::as_u64)
            .and_then(wmi_form_factor_name)
            .map(str::to_string);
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
        let voltage_mv = item
            .get("ConfiguredVoltage")
            .and_then(Value::as_u64)
            .and_then(|v| u32::try_from(v).ok())
            .and_then(clean_voltage_mv);
        let speed_mts = configured.or(rated);
        let distinct_rated = rated.filter(|&r| Some(r) != speed_mts);

        slots.push(MemorySlot {
            id: String::new(),
            locator,
            bank_locator,
            populated: true,
            size_bytes,
            manufacturer: item
                .get("Manufacturer")
                .and_then(Value::as_str)
                .and_then(normalize_manufacturer),
            part_number: item
                .get("PartNumber")
                .and_then(Value::as_str)
                .and_then(clean_field),
            mem_type: smbios_type.or(legacy_type).map(str::to_string),
            form_factor,
            speed_mts,
            rated_speed_mts: distinct_rated,
            voltage_mv,
        });
    }

    finalize_inventory(
        (total_slots > 0).then_some(total_slots),
        (max_capacity_bytes > 0).then_some(max_capacity_bytes),
        ecc,
        slots,
    )
}

fn finalize_inventory(
    total_slots: Option<u32>,
    max_capacity_bytes: Option<u64>,
    ecc: Option<String>,
    mut slots: Vec<MemorySlot>,
) -> Option<MemoryInventory> {
    let populated = slots.iter().filter(|s| s.populated).count();
    if populated == 0 {
        return None;
    }
    for (idx, slot) in slots.iter_mut().enumerate() {
        slot.id = format!("slot:{idx}");
    }
    let total_slots = total_slots
        .filter(|&s| s > 0)
        .map(|s| s.min(MAX_MEMORY_SLOTS).max(populated as u32));
    let max_capacity_bytes = max_capacity_bytes.and_then(clean_max_capacity);
    Some(MemoryInventory {
        total_slots,
        unified: false,
        max_capacity_bytes,
        ecc,
        slots,
        requires_root: false,
        locked_user: None,
    })
}

/// Formats a byte count in human-readable binary units (`GiB` / `MiB` / `TiB`).
pub fn format_bytes(bytes: u64) -> String {
    const KIB: f64 = 1024.0;
    const MIB: f64 = KIB * 1024.0;
    const GIB: f64 = MIB * 1024.0;
    const TIB: f64 = GIB * 1024.0;

    let b = bytes as f64;
    let (val, unit) = if b >= TIB {
        (b / TIB, "TiB")
    } else if b >= GIB {
        (b / GIB, "GiB")
    } else if b >= MIB {
        (b / MIB, "MiB")
    } else if b >= KIB {
        (b / KIB, "KiB")
    } else {
        return format!("{bytes} B");
    };
    if (val - val.round()).abs() < 0.05 {
        format!("{} {unit}", val.round() as u64)
    } else {
        format!("{val:.1} {unit}")
    }
}

/// Formats millivolts as volts (e.g. `1100` → `1.10 V`).
pub fn format_voltage(mv: u32) -> String {
    format!("{:.2} V", (mv as f64) / 1000.0)
}

/// Minimal standard Base64 decoder bounded to `max_bytes` decoded output.
fn decode_base64_bounded(input: &str, max_bytes: usize) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    let mut buf: u32 = 0;
    let mut bits: u8 = 0;
    let mut ended = false;

    for b in input.bytes() {
        if b.is_ascii_whitespace() {
            continue;
        }
        if b == b'=' {
            ended = true;
            continue;
        }
        if ended {
            return None;
        }
        let val = match b {
            b'A'..=b'Z' => b - b'A',
            b'a'..=b'z' => b - b'a' + 26,
            b'0'..=b'9' => b - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => return None,
        };
        buf = (buf << 6) | (val as u32);
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            if out.len() >= max_bytes {
                return None;
            }
            out.push(((buf >> bits) & 0xFF) as u8);
        }
    }
    (!out.is_empty()).then_some(out)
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
    let first = raw.split_whitespace().next()?;
    let val: u32 = first.parse().ok()?;
    clean_speed(val)
}

fn clean_speed(v: u32) -> Option<u32> {
    if v == u16::MAX as u32 {
        return None;
    }
    (100..=100_000).contains(&v).then_some(v)
}

fn parse_voltage_mv(raw: &str) -> Option<u32> {
    let s = raw.trim();
    let mut parts = s.split_whitespace();
    let num: f64 = parts.next()?.parse().ok()?;
    if !num.is_finite() || num <= 0.0 {
        return None;
    }
    let unit = parts.next().unwrap_or("V").to_ascii_lowercase();
    let mv = match unit.as_str() {
        "v" => (num * 1000.0).round() as u32,
        "mv" => num.round() as u32,
        _ => return None,
    };
    clean_voltage_mv(mv)
}

fn clean_voltage_mv(mv: u32) -> Option<u32> {
    // Plausible DRAM voltage: 0.50 V – 5.00 V.
    (500..=5000).contains(&mv).then_some(mv)
}

/// Sanitizes a POSIX username reported alongside `DMI_LOCKED_MARKER`.
/// Requires an alphanumeric or `_` leading byte to prevent option injection (`-R`, `.`, `..`).
pub fn sanitize_username(raw: &str) -> Option<String> {
    let s = raw.trim();
    let bytes = s.as_bytes();
    if bytes.is_empty() || bytes.len() > 64 {
        return None;
    }
    if !(bytes[0].is_ascii_alphanumeric() || bytes[0] == b'_') {
        return None;
    }
    if !bytes[1..]
        .iter()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'))
    {
        return None;
    }
    Some(s.to_string())
}

fn clean_slot_count(n: u32) -> Option<u32> {
    if n == 0 || n == u16::MAX as u32 || n > MAX_MEMORY_SLOTS {
        None
    } else {
        Some(n)
    }
}

fn clean_max_capacity(bytes: u64) -> Option<u64> {
    if bytes == 0 || bytes > MAX_PLAUSIBLE_CAPACITY_BYTES {
        None
    } else {
        Some(bytes)
    }
}

fn sanitize_dmi_str(raw: &str, max_bytes: usize) -> String {
    let mut cleaned = String::with_capacity(raw.len().min(max_bytes));
    let mut prev_space = true;
    for ch in raw.chars() {
        if ch.is_control() {
            continue;
        }
        if ch.is_whitespace() {
            if !prev_space {
                if cleaned.len() + 1 > max_bytes {
                    break;
                }
                cleaned.push(' ');
                prev_space = true;
            }
            continue;
        }
        if cleaned.len() + ch.len_utf8() > max_bytes {
            break;
        }
        cleaned.push(ch);
        prev_space = false;
    }
    while cleaned.ends_with(' ') {
        cleaned.pop();
    }
    cleaned
}

fn clean_ecc_text(raw: &str) -> Option<String> {
    let s = sanitize_dmi_str(raw, MAX_META_BYTES);
    if s.eq_ignore_ascii_case("none") {
        return Some("None".to_string());
    }
    if is_placeholder(&s) {
        return None;
    }
    Some(s)
}

fn is_placeholder(s: &str) -> bool {
    let lower = s.trim().to_ascii_lowercase();
    if lower.is_empty() {
        return true;
    }
    if matches!(
        lower.as_str(),
        "-" | "--"
            | "unknown"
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
    let stripped = lower.strip_prefix("0x").unwrap_or(&lower);
    stripped.len() >= 2
        && (stripped.bytes().all(|b| b == b'0') || stripped.bytes().all(|b| b == b'f'))
}

fn clean_field(raw: &str) -> Option<String> {
    let s = sanitize_dmi_str(raw, MAX_META_BYTES);
    if is_placeholder(&s) {
        None
    } else {
        Some(s)
    }
}

fn clean_locator(raw: &str) -> Option<String> {
    let s = sanitize_dmi_str(raw, MAX_META_BYTES);
    if is_placeholder(&s) {
        None
    } else {
        Some(s)
    }
}

fn clean_mem_type(raw: &str) -> Option<String> {
    let s = sanitize_dmi_str(raw, MAX_META_BYTES);
    if is_placeholder(&s) || s.eq_ignore_ascii_case("dram") {
        None
    } else {
        Some(s)
    }
}

fn normalize_manufacturer(raw: &str) -> Option<String> {
    let s = sanitize_dmi_str(raw, MAX_META_BYTES);
    if is_placeholder(&s) {
        return None;
    }
    if let Some(jedec) = decode_jedec_manufacturer(&s) {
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
    Some(s)
}

/// Decodes common JEDEC JEP106 manufacturer codes (e.g. `0x80AD`, `0x80CE`).
fn decode_jedec_manufacturer(raw: &str) -> Option<&'static str> {
    let trimmed = raw.trim();
    let hex = trimmed
        .strip_prefix("0x")
        .or_else(|| trimmed.strip_prefix("0X"))
        .unwrap_or(trimmed);
    if hex.len() < 4 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let code = u16::from_str_radix(&hex[..4], 16).ok()?;
    let bank = ((code >> 8) & 0x7F) as u8;
    let id = (code & 0x7F) as u8;
    match (bank, id) {
        (0x00, 0x2C) => Some("Micron"),
        (0x00, 0x2D) => Some("SK Hynix"),
        (0x00, 0x4E) => Some("Samsung"),
        (0x00, 0x01) => Some("AMD"),
        (0x00, 0x09) => Some("Intel"),
        (0x01, 0x18) => Some("Kingston"),
        (0x01, 0x4F) => Some("Transcend"),
        (0x01, 0x7A) => Some("Apacer"),
        (0x02, 0x1E) => Some("Corsair"),
        (0x02, 0x7E) => Some("Elpida"),
        (0x03, 0x0B) => Some("Nanya"),
        (0x04, 0x4B) => Some("ADATA"),
        (0x04, 0x4D) => Some("G.Skill"),
        (0x04, 0x6F) => Some("Team Group"),
        (0x05, 0x02) => Some("Patriot"),
        (0x05, 0x1B) => Some("Crucial"),
        (0x05, 0x51) => Some("Qimonda"),
        (0x06, 0x71) => Some("Innodisk"),
        (0x08, 0x18) => Some("Klevv"),
        _ => None,
    }
}

/// DMTF SMBIOS Table 74 (`Physical Memory Array — Error Correction Types`).
fn smbios_ecc_name(code: u8) -> Option<&'static str> {
    match code {
        0x03 => Some("None"),
        0x04 => Some("Parity"),
        0x05 => Some("Single-bit ECC"),
        0x06 => Some("Multi-bit ECC"),
        0x07 => Some("CRC"),
        _ => None,
    }
}

/// DMTF SMBIOS Table 76 (`Memory Device — Form Factor`).
fn smbios_form_factor_name(code: u8) -> Option<&'static str> {
    match code {
        0x03 => Some("SIMM"),
        0x04 => Some("SIP"),
        0x05 => Some("Chip"),
        0x06 => Some("DIP"),
        0x07 => Some("ZIP"),
        0x08 => Some("Proprietary Card"),
        0x09 => Some("DIMM"),
        0x0A => Some("TSOP"),
        0x0B => Some("Row of Chips"),
        0x0C => Some("RIMM"),
        0x0D => Some("SODIMM"),
        0x0E => Some("SRIMM"),
        0x0F => Some("FB-DIMM"),
        0x10 => Some("Die"),
        0x11 => Some("CAMM"),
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

/// CIM / WMI `Win32_PhysicalMemory.FormFactor` enum (differs from SMBIOS Table 76).
fn wmi_form_factor_name(code: u64) -> Option<&'static str> {
    match code {
        2 => Some("SIP"),
        3 => Some("DIP"),
        4 => Some("ZIP"),
        5 => Some("SOJ"),
        6 => Some("Proprietary Card"),
        7 => Some("SIMM"),
        8 => Some("DIMM"),
        9 => Some("TSOP"),
        10 => Some("PGA"),
        11 => Some("RIMM"),
        12 => Some("SODIMM"),
        13 => Some("SRIMM"),
        14 => Some("SMD"),
        15 => Some("SSMP"),
        16 => Some("QFP"),
        17 => Some("TQFP"),
        18 => Some("SOIC"),
        19 => Some("LCC"),
        20 => Some("PLCC"),
        21 => Some("BGA"),
        22 => Some("FPBGA"),
        23 => Some("LGA"),
        24 => Some("FB-DIMM"),
        _ => None,
    }
}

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

    fn encode_base64(bytes: &[u8]) -> String {
        const TABLE: &[u8; 64] =
            b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let mut out = String::new();
        for chunk in bytes.chunks(3) {
            let b0 = chunk[0] as u32;
            let b1 = chunk.get(1).copied().unwrap_or(0) as u32;
            let b2 = chunk.get(2).copied().unwrap_or(0) as u32;
            let n = (b0 << 16) | (b1 << 8) | b2;
            out.push(TABLE[((n >> 18) & 63) as usize] as char);
            out.push(TABLE[((n >> 12) & 63) as usize] as char);
            out.push(if chunk.len() > 1 {
                TABLE[((n >> 6) & 63) as usize] as char
            } else {
                '='
            });
            out.push(if chunk.len() > 2 {
                TABLE[(n & 63) as usize] as char
            } else {
                '='
            });
        }
        out
    }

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

    fn make_type16(
        handle: u16,
        array_use: u8,
        ecc_code: u8,
        max_cap_kib: u32,
        num_devices: u16,
    ) -> Vec<u8> {
        let mut f = vec![0u8; 0x17];
        f[0] = 16;
        f[1] = f.len() as u8;
        f[2..4].copy_from_slice(&handle.to_le_bytes());
        f[0x04] = 0x03;
        f[0x05] = array_use;
        f[0x06] = ecc_code;
        f[0x07..0x0B].copy_from_slice(&max_cap_kib.to_le_bytes());
        f[0x0D..0x0F].copy_from_slice(&num_devices.to_le_bytes());
        f
    }

    #[allow(clippy::too_many_arguments)]
    fn make_type17(
        handle: u16,
        array_handle: u16,
        size_raw: u16,
        ext_size_mib: u32,
        form_factor: u8,
        dev_loc_idx: u8,
        bank_loc_idx: u8,
        mem_type: u8,
        speed: u16,
        mfg_idx: u8,
        part_idx: u8,
        configured_speed: u16,
        voltage_mv: u16,
    ) -> Vec<u8> {
        let mut f = vec![0u8; 0x28];
        f[0] = 17;
        f[1] = f.len() as u8;
        f[2..4].copy_from_slice(&handle.to_le_bytes());
        f[0x04..0x06].copy_from_slice(&array_handle.to_le_bytes());
        f[0x0C..0x0E].copy_from_slice(&size_raw.to_le_bytes());
        f[0x0E] = form_factor;
        f[0x10] = dev_loc_idx;
        f[0x11] = bank_loc_idx;
        f[0x12] = mem_type;
        f[0x15..0x17].copy_from_slice(&speed.to_le_bytes());
        f[0x17] = mfg_idx;
        f[0x1A] = part_idx;
        f[0x1C..0x20].copy_from_slice(&ext_size_mib.to_le_bytes());
        f[0x20..0x22].copy_from_slice(&configured_speed.to_le_bytes());
        f[0x26..0x28].copy_from_slice(&voltage_mv.to_le_bytes());
        f
    }

    #[test]
    fn smbios_parses_slots_empty_ecc_voltage_and_ignores_unknown_ffff_speed() {
        let mut table = Vec::new();
        // System Memory Array: 4 slots, 128 GiB max, Multi-bit ECC (0x06).
        push_smbios_struct(
            &mut table,
            &make_type16(0x0010, 0x03, 0x06, 128 * 1024 * 1024, 4),
            &[],
        );
        // Non-system Flash array (0x05): ignored.
        push_smbios_struct(&mut table, &make_type16(0x0020, 0x05, 0x03, 0, 1), &[]);
        // Empty slot.
        push_smbios_struct(
            &mut table,
            &make_type17(0x0011, 0x0010, 0, 0, 0x09, 1, 2, 0x02, 0, 0, 0, 0, 0),
            &["DIMM_A1", "BANK 0"],
        );
        // 32 GiB Extended Size DDR5 DIMM, 5600 rated / 4800 configured, 1100 mV, Samsung JEDEC.
        push_smbios_struct(
            &mut table,
            &make_type17(
                0x0012, 0x0010, 0x7FFF, 32768, 0x09, 1, 2, 0x22, 5600, 3, 4, 4800, 1100,
            ),
            &["DIMM_A2", "BANK 0", "0x80CE", "M323R4GA3BB0-CQKOL"],
        );
        // 16 GiB standard size with 0xFFFF unknown configured speed -> falls back to rated 4800.
        push_smbios_struct(
            &mut table,
            &make_type17(
                0x0013, 0x0010, 16384, 0, 0x09, 1, 2, 0x22, 4800, 3, 4, 0xFFFF, 1100,
            ),
            &["DIMM_B2", "BANK 1", "SK Hynix", "Not Specified"],
        );
        // Non-system flash module: ignored.
        push_smbios_struct(
            &mut table,
            &make_type17(0x0021, 0x0020, 64, 0, 0x05, 1, 0, 0x0F, 0, 0, 0, 0, 0),
            &["FLASH0"],
        );
        push_smbios_struct(&mut table, &[127, 4, 0xFF, 0xFF], &[]);

        let b64 = format!("{DMI_B64_MARKER}\n{}\n", encode_base64(&table));
        let inv = parse_auto(&b64);
        assert!(!inv.requires_root);
        assert_eq!(inv.total_slots, Some(4));
        assert_eq!(inv.populated_count(), 2);
        assert_eq!(inv.empty_count(), 2);
        assert_eq!(inv.ecc.as_deref(), Some("Multi-bit ECC"));
        assert_eq!(inv.max_capacity_bytes, Some(128 * 1024 * 1024 * 1024));
        assert_eq!(inv.slots.len(), 3);
        assert!(!inv.slots[0].populated);
        assert_eq!(inv.slots[0].locator.as_deref(), Some("DIMM_A1"));
        assert_eq!(inv.slots[1].manufacturer.as_deref(), Some("Samsung"));
        assert_eq!(inv.slots[1].speed_mts, Some(4800));
        assert_eq!(inv.slots[1].rated_speed_mts, Some(5600));
        assert_eq!(inv.slots[1].voltage_mv, Some(1100));
        assert_eq!(inv.slots[1].form_factor.as_deref(), Some("DIMM"));
        assert_eq!(inv.slots[2].speed_mts, Some(4800));
        assert_eq!(inv.slots[2].part_number, None);
        assert_eq!(
            inv.compact_spec().as_deref(),
            Some("DDR5 · 4800 MT/s · Multi-bit ECC")
        );
    }

    #[test]
    fn dmi_locked_marker_sets_requires_root() {
        let inv = parse_auto("__SBM_DMI_LOCKED__\n");
        assert!(inv.requires_root);
        assert_eq!(inv.locked_user, None);
        assert_eq!(inv.populated_count(), 0);

        let with_user = parse_auto("__SBM_DMI_LOCKED__:sbm\n");
        assert!(with_user.requires_root);
        assert_eq!(with_user.locked_user.as_deref(), Some("sbm"));

        let bad_user = parse_auto("__SBM_DMI_LOCKED__:sbm; rm -rf /\n");
        assert!(bad_user.requires_root);
        assert_eq!(bad_user.locked_user, None);

        assert_eq!(sanitize_username("-R"), None);
        assert_eq!(sanitize_username("."), None);
        assert_eq!(sanitize_username(".."), None);
        assert_eq!(sanitize_username("_svc-1.a").as_deref(), Some("_svc-1.a"));
    }

    #[cfg(unix)]
    #[test]
    fn posix_probe_commands_parse_cleanly_under_sh() {
        const MAX_CMD_LEN: usize = 4096;
        for (name, cmd) in [
            ("LINUX_MEM_HW_CMD", LINUX_MEM_HW_CMD),
            ("LINUX_ROOT_MEM_HW_CMD", LINUX_ROOT_MEM_HW_CMD),
            ("DARWIN_MEM_HW_CMD", DARWIN_MEM_HW_CMD),
            ("WINDOWS_MEM_HW_CMD", WINDOWS_MEM_HW_CMD),
            ("LIVE_POSIX_MEM_HW_CMD", LIVE_POSIX_MEM_HW_CMD),
        ] {
            assert!(
                cmd.len() <= MAX_CMD_LEN,
                "{name} length {} exceeds MAX_CMD_LEN ({MAX_CMD_LEN})",
                cmd.len()
            );
        }
        for (name, cmd) in [
            ("LINUX_MEM_HW_CMD", LINUX_MEM_HW_CMD),
            ("LINUX_ROOT_MEM_HW_CMD", LINUX_ROOT_MEM_HW_CMD),
            ("DARWIN_MEM_HW_CMD", DARWIN_MEM_HW_CMD),
            ("LIVE_POSIX_MEM_HW_CMD", LIVE_POSIX_MEM_HW_CMD),
        ] {
            let status = std::process::Command::new("/bin/sh")
                .args(["-n", "-c", cmd])
                .status()
                .expect("spawn /bin/sh");
            assert!(status.success(), "{name} failed `/bin/sh -n` syntax check");
        }
    }

    #[cfg(unix)]
    #[test]
    fn wsl_fallback_recovers_from_dead_interop_socket() {
        use std::os::unix::fs::PermissionsExt;
        use std::os::unix::net::UnixListener;

        let base = std::env::temp_dir().join(format!("sbm_mw_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let no_dmi = base.join("no-dmi");
        let binfmt = base.join("bf");
        let wsl_run = base.join("r");
        let stub_bin = base.join("bin");
        let ps_bin_dir = base.join("mntc/Windows/System32/WindowsPowerShell/v1.0");
        std::fs::create_dir_all(&binfmt).unwrap();
        std::fs::create_dir_all(&wsl_run).unwrap();
        std::fs::create_dir_all(&stub_bin).unwrap();
        std::fs::create_dir_all(&ps_bin_dir).unwrap();
        std::fs::write(binfmt.join("WSLInterop"), "enabled\n").unwrap();
        // Shadow any host `dmidecode` so the test deterministically exercises
        // the WSL PowerShell fallback on Linux machines with dmidecode.
        let stub_dmi = stub_bin.join("dmidecode");
        std::fs::write(&stub_dmi, "#!/bin/sh\nexit 1\n").unwrap();
        std::fs::set_permissions(&stub_dmi, std::fs::Permissions::from_mode(0o755)).unwrap();

        let dead_sock = wsl_run.join("1_interop");
        let live_sock = wsl_run.join("2_interop");
        let _l1 = UnixListener::bind(&dead_sock).unwrap();
        let _l2 = UnixListener::bind(&live_sock).unwrap();

        let stub_ps = ps_bin_dir.join("powershell.exe");
        std::fs::write(
            &stub_ps,
            format!(
                "#!/bin/sh\nif [ \"${{WSL_INTEROP:-}}\" = \"{}\" ]; then printf '%s\\n' '{{\"arrays\":[{{\"Use\":3,\"MemoryDevices\":2}}],\"modules\":[{{\"DeviceLocator\":\"DIMM_A1\",\"Manufacturer\":\"Samsung\",\"Capacity\":17179869184,\"ConfiguredClockSpeed\":5600,\"SMBIOSMemoryType\":34}}]}}'; exit 0; fi\nexit 1\n",
                live_sock.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&stub_ps, std::fs::Permissions::from_mode(0o755)).unwrap();

        let cmd = LINUX_MEM_HW_CMD
            .replace("/sys/firmware/dmi/tables/DMI", no_dmi.to_str().unwrap())
            .replace("/proc/sys/fs/binfmt_misc", binfmt.to_str().unwrap())
            .replace("/mnt/c", base.join("mntc").to_str().unwrap())
            .replace("/run/WSL", wsl_run.to_str().unwrap());
        let path_env = format!("{}:/usr/bin:/bin", stub_bin.display());

        let out = std::process::Command::new("/bin/sh")
            .env("PATH", &path_env)
            .env("WSL_INTEROP", dead_sock.to_str().unwrap())
            .args(["-c", &cmd])
            .output()
            .expect("run sh");
        assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
        let inv = parse_auto(&String::from_utf8_lossy(&out.stdout));
        assert_eq!(inv.total_slots, Some(2));
        assert_eq!(inv.populated_count(), 1);
        assert_eq!(inv.slots[0].manufacturer.as_deref(), Some("Samsung"));
        assert_eq!(inv.slots[0].speed_mts, Some(5600));

        // Exhausted socket failures propagate non-zero exit status.
        std::fs::write(&stub_ps, "#!/bin/sh\nexit 42\n").unwrap();
        let failed = std::process::Command::new("/bin/sh")
            .env("PATH", &path_env)
            .env("WSL_INTEROP", dead_sock.to_str().unwrap())
            .args(["-c", &cmd])
            .output()
            .expect("run sh");
        let _ = std::fs::remove_dir_all(&base);
        assert_eq!(failed.status.code(), Some(42));
        assert!(failed.stdout.is_empty());
    }

    #[test]
    fn dmidecode_macos_windows_and_spec_types() {
        assert_eq!(smbios_memory_type_name(0x24), Some("HBM3"));
        assert_eq!(smbios_memory_type_name(0x25), Some("MRDIMM"));
        assert_eq!(decode_jedec_manufacturer("0x86F1"), Some("Innodisk"));
        assert_eq!(decode_jedec_manufacturer("0x0898"), Some("Klevv"));
        assert_eq!(wmi_form_factor_name(2), Some("SIP"));
        assert_eq!(wmi_form_factor_name(3), Some("DIP"));
        assert_eq!(wmi_form_factor_name(4), Some("ZIP"));
        assert_eq!(wmi_form_factor_name(5), Some("SOJ"));
        assert_eq!(wmi_form_factor_name(8), Some("DIMM"));
        assert_eq!(wmi_form_factor_name(12), Some("SODIMM"));

        let apple_silicon = r#"{
  "SPMemoryDataType": [{
    "dimm_manufacturer": "Micron",
    "dimm_type": "LPDDR5",
    "SPMemoryDataType": "64 GB"
  }]
}"#;
        let mac = parse_auto(apple_silicon);
        assert_eq!(mac.total_slots, None);
        assert!(mac.unified);
        assert_eq!(mac.populated_count(), 1);
        assert_eq!(mac.slots[0].manufacturer.as_deref(), Some("Micron"));
        assert_eq!(mac.slots[0].mem_type.as_deref(), Some("LPDDR5"));
        assert_eq!(mac.slots[0].size_bytes, 64 * 1024 * 1024 * 1024);

        let win_no_arrays = r#"{"arrays":[],"modules":[{"DeviceLocator":"DIMM_A1","Capacity":17179869184,"FormFactor":8}]}"#;
        let win_unknown_slots = parse_auto(win_no_arrays);
        assert_eq!(win_unknown_slots.total_slots, None);
        assert!(!win_unknown_slots.unified);
        assert_eq!(win_unknown_slots.populated_count(), 1);

        let win_json = "\u{FEFF}".to_string()
            + r#"{
  "arrays": [
    {"Use": 3, "MemoryDevices": 4, "MaxCapacity": 134217728, "MemoryErrorCorrection": 3},
    {"Use": 5, "MemoryDevices": 2, "MaxCapacity": 1024, "MemoryErrorCorrection": 3}
  ],
  "modules": [
    {
      "DeviceLocator": "DIMM_A2",
      "BankLabel": "0",
      "Manufacturer": "04CD",
      "PartNumber": "F5-6000J3038F16G",
      "Capacity": 17179869184,
      "ConfiguredClockSpeed": 6000,
      "Speed": 4800,
      "SMBIOSMemoryType": 34,
      "FormFactor": 8,
      "ConfiguredVoltage": 1350
    },
    {
      "DeviceLocator": "SODIMM_B1",
      "BankLabel": "1",
      "Manufacturer": "Micron",
      "PartNumber": "-",
      "Capacity": 17179869184,
      "Speed": 5600,
      "SMBIOSMemoryType": 34,
      "FormFactor": 12
    }
  ]
}"#;
        let win = parse_auto(&win_json);
        assert_eq!(win.total_slots, Some(4)); // Flash array (Use=5) excluded
        assert_eq!(win.populated_count(), 2);
        assert_eq!(win.empty_count(), 2);
        assert_eq!(win.slots[0].manufacturer.as_deref(), Some("G.Skill"));
        assert_eq!(win.slots[0].bank_locator.as_deref(), Some("0"));
        assert_eq!(win.slots[0].form_factor.as_deref(), Some("DIMM"));
        assert_eq!(win.slots[0].speed_mts, Some(6000));
        assert_eq!(win.slots[0].rated_speed_mts, Some(4800));
        assert_eq!(win.slots[0].voltage_mv, Some(1350));
        assert_eq!(win.slots[1].form_factor.as_deref(), Some("SODIMM"));
        assert_eq!(win.slots[1].part_number, None); // "-" placeholder filtered

        // Sentinel values (0xFFFF devices, 0xFFFF_FFFF max cap) are ignored.
        let mut sentinel_table = Vec::new();
        push_smbios_struct(
            &mut sentinel_table,
            &make_type16(0x0010, 0x03, 0x03, u32::MAX, u16::MAX),
            &[],
        );
        push_smbios_struct(
            &mut sentinel_table,
            &make_type17(0x0011, 0x0010, 16384, 0, 0x09, 1, 0, 0x22, 4800, 0, 0, 4800, 1100),
            &["DIMM0"],
        );
        push_smbios_struct(&mut sentinel_table, &[127, 4, 0xFF, 0xFF], &[]);
        let sentinel_inv = parse_smbios_memory(&sentinel_table).unwrap();
        assert_eq!(sentinel_inv.total_slots, Some(1));
        assert_eq!(sentinel_inv.max_capacity_bytes, None);

        // SMBIOS Type 17 `size_raw == 0xFFFF` (unknown size) marks installed even without metadata.
        let mut unknown_size_table = Vec::new();
        push_smbios_struct(
            &mut unknown_size_table,
            &make_type16(0x0010, 0x03, 0x03, 0, 2),
            &[],
        );
        push_smbios_struct(
            &mut unknown_size_table,
            &make_type17(0x0011, 0x0010, 0xFFFF, 0, 0x09, 1, 0, 0x02, 0, 0, 0, 0, 0),
            &["DIMM_A1"],
        );
        push_smbios_struct(
            &mut unknown_size_table,
            &make_type17(0x0012, 0x0010, 0, 0, 0x09, 1, 0, 0x02, 0, 0, 0, 0, 0),
            &["DIMM_A2"],
        );
        push_smbios_struct(&mut unknown_size_table, &[127, 4, 0xFF, 0xFF], &[]);
        let unknown_bin = parse_smbios_memory(&unknown_size_table).unwrap();
        assert_eq!(unknown_bin.populated_count(), 1);
        assert_eq!(unknown_bin.empty_count(), 1);
        assert!(unknown_bin.slots[0].populated);
        assert_eq!(unknown_bin.slots[0].size_bytes, 0);
        assert!(!unknown_bin.slots[1].populated);

        let dmi_text = r#"# dmidecode 3.5
Handle 0x0010, DMI type 16, 23 bytes
Physical Memory Array
	Location: System Board Or Motherboard
	Use: System Memory
	Error Correction Type: None
	Maximum Capacity: 128 GB
	Number Of Devices: 3

Handle 0x0011, DMI type 17, 92 bytes
Memory Device
	Array Handle: 0x0010
	Size: 32 GB
	Form Factor: SODIMM
	Locator: DIMM 0
	Bank Locator: P0 CHANNEL A
	Type: DDR5
	Speed: 5600 MT/s
	Manufacturer: Crucial
	Part Number: CT32G56C46S5
	Configured Memory Speed: 5200 MT/s
	Configured Voltage: 1.1 V

Handle 0x0012, DMI type 17, 92 bytes
Memory Device
	Array Handle: 0x0010
	Size: Unknown
	Form Factor: SODIMM
	Locator: DIMM 1
	Type: DDR5
	Manufacturer: Samsung

Handle 0x0013, DMI type 17, 92 bytes
Memory Device
	Array Handle: 0x0010
	Size: No Module Installed
	Form Factor: SODIMM
	Locator: DIMM 2
"#;
        let dmi = parse_auto(dmi_text);
        assert_eq!(dmi.total_slots, Some(3));
        assert_eq!(dmi.populated_count(), 2);
        assert_eq!(dmi.empty_count(), 1);
        assert_eq!(dmi.ecc.as_deref(), Some("None"));
        assert_eq!(dmi.max_capacity_bytes, Some(128 * 1024 * 1024 * 1024));
        assert_eq!(dmi.slots[0].manufacturer.as_deref(), Some("Crucial"));
        assert_eq!(dmi.slots[0].speed_mts, Some(5200));
        assert_eq!(dmi.slots[0].rated_speed_mts, Some(5600));
        assert_eq!(dmi.slots[0].voltage_mv, Some(1100));
        assert!(dmi.slots[1].populated);
        assert_eq!(dmi.slots[1].size_bytes, 0);
        assert_eq!(dmi.slots[1].manufacturer.as_deref(), Some("Samsung"));
        assert!(!dmi.slots[2].populated);
    }
}
