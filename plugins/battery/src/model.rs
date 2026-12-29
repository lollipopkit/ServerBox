//! Pure battery parsers across Linux (`/sys/class/power_supply`), macOS
//! (`pmset -g batt`), and Windows (`Win32_Battery`).
//!
//! Zero host crate dependencies and zero `regex` dependency.

use std::collections::HashMap;

use serde::{Deserialize, Serialize};
use serde_json::Value;

macro_rules! ps_battery_expr {
    () => {
        r#"Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Select-Object Name,EstimatedChargeRemaining,BatteryStatus | ConvertTo-Json -Compress"#
    };
}

macro_rules! wsl_ps_battery_fallback {
    () => {
        concat!(
            r#"if [ "$found" -eq 0 ] && { grep -qx enabled /proc/sys/fs/binfmt_misc/WSLInterop /proc/sys/fs/binfmt_misc/WSLInterop-late 2>/dev/null || command -v powershell.exe >/dev/null 2>&1 || command -v pwsh.exe >/dev/null 2>&1; }; then _ps=$(command -v powershell.exe 2>/dev/null || command -v pwsh.exe 2>/dev/null || true); for _d in /mnt/c /c; do [ -n "$_ps" ] || [ ! -x "$_d/Windows/System32/WindowsPowerShell/v1.0/powershell.exe" ] || _ps="$_d/Windows/System32/WindowsPowerShell/v1.0/powershell.exe"; done; if [ -n "$_ps" ]; then _pc='"#,
            ps_battery_expr!(),
            r#"'; _rw(){ "$_ps" -NoProfile -NonInteractive -InputFormat None -Command "$_pc" </dev/null 2>/dev/null; }; if [ ! -S "${WSL_INTEROP:-}" ] && [ -d /run/WSL ]; then _ws=$(ls -dt /run/WSL/*_interop 2>/dev/null | head -n 1); [ -S "$_ws" ] && WSL_INTEROP="$_ws" && export WSL_INTEROP; fi; _pw=$(_rw); _rc=$?; if [ "$_rc" -ne 0 ] && [ -d /run/WSL ]; then for _ws in $(ls -dt /run/WSL/*_interop 2>/dev/null | head -n 3); do [ -S "$_ws" ] && [ "$_ws" != "${WSL_INTEROP:-}" ] || continue; if _pw=$(WSL_INTEROP="$_ws"; export WSL_INTEROP; _rw); then _rc=0; break; fi; done; fi; if [ "$_rc" -eq 0 ]; then [ -z "$_pw" ] || printf '%s\n' "$_pw"; else exit "$_rc"; fi; fi; fi"#,
        )
    };
}

pub const LINUX_BATTERY_CMD: &str = concat!(
    r#"(found=0; for f in /sys/class/power_supply/*/uevent; do if [ -r "$f" ]; then found=1; cat "$f" 2>/dev/null; echo; fi; done; "#,
    wsl_ps_battery_fallback!(),
    r#")"#,
);

pub const DARWIN_BATTERY_CMD: &str = "pmset -g batt 2>/dev/null";

pub const WINDOWS_BATTERY_CMD: &str = concat!(
    r#"powershell -NoProfile -NonInteractive -InputFormat None -Command ""#,
    ps_battery_expr!(),
    r#"""#,
);

/// Single-RTT POSIX live command supporting Linux, macOS, and WSL/Windows.
/// Note: WSL2 exposes an empty `/sys/class/power_supply` directory, so track
/// whether any readable `uevent` was found before falling through to Windows.
pub const LIVE_BATTERY_CMD: &str = concat!(
    r#"(found=0; if [ -d /sys/class/power_supply ]; then for f in /sys/class/power_supply/*/uevent; do if [ -r "$f" ]; then found=1; cat "$f" 2>/dev/null; echo; fi; done; elif command -v pmset >/dev/null 2>&1; then found=1; pmset -g batt 2>/dev/null; fi; "#,
    wsl_ps_battery_fallback!(),
    r#")"#,
);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum BatteryStatus {
    Charging,
    Discharging,
    Full,
    NotCharging,
    Low,
    Critical,
    PartiallyCharged,
    Unknown,
}

impl BatteryStatus {
    pub fn parse_linux(raw: Option<&str>) -> Self {
        match raw.map(str::trim) {
            Some(s) if s.eq_ignore_ascii_case("Charging") => Self::Charging,
            Some(s) if s.eq_ignore_ascii_case("Discharging") => Self::Discharging,
            Some(s) if s.eq_ignore_ascii_case("Full") => Self::Full,
            Some(s) if s.eq_ignore_ascii_case("Not charging") => Self::NotCharging,
            Some(s) if s.eq_ignore_ascii_case("Low") => Self::Low,
            Some(s) if s.eq_ignore_ascii_case("Critical") => Self::Critical,
            Some(s) if s.eq_ignore_ascii_case("Partially charged") => Self::PartiallyCharged,
            _ => Self::Unknown,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Charging => "Charging",
            Self::Discharging => "Discharging",
            Self::Full => "Full",
            Self::NotCharging => "Not charging",
            Self::Low => "Low",
            Self::Critical => "Critical",
            Self::PartiallyCharged => "Partially charged",
            Self::Unknown => "Unknown",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BatteryItem {
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub percent: Option<i64>,
    pub status: BatteryStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cycle: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tech: Option<String>,
}

/// Parses Linux `/sys/class/power_supply/*/uevent` multi-block output.
///
/// Only power supplies reporting a capacity (actual batteries, not mains/AC
/// adapters) are kept.
pub fn parse_linux_batteries(raw: &str) -> Vec<BatteryItem> {
    let mut batteries = Vec::new();
    let mut block: Vec<&str> = Vec::new();
    for line in raw.lines() {
        if !line.trim().is_empty() {
            block.push(line);
            continue;
        }
        if let Some(b) = parse_linux_block(&block) {
            batteries.push(b);
        }
        block.clear();
    }
    if let Some(b) = parse_linux_block(&block) {
        batteries.push(b);
    }
    batteries
}

fn parse_linux_block(lines: &[&str]) -> Option<BatteryItem> {
    if lines.is_empty() {
        return None;
    }
    let mut map = HashMap::new();
    for line in lines {
        if let Some((k, v)) = line.split_once('=') {
            map.insert(k.trim(), v.trim());
        }
    }
    if let Some(kind) = map.get("POWER_SUPPLY_TYPE")
        && !kind.eq_ignore_ascii_case("Battery")
    {
        return None;
    }
    let percent = map
        .get("POWER_SUPPLY_CAPACITY")
        .and_then(|v| v.parse::<i64>().ok())
        .map(|v| v.clamp(0, 100));
    percent?;
    let name = map
        .get("POWER_SUPPLY_MODEL_NAME")
        .or_else(|| map.get("POWER_SUPPLY_NAME"))
        .filter(|s| !s.is_empty())
        .copied()
        .unwrap_or("Battery")
        .to_string();
    let cycle = map
        .get("POWER_SUPPLY_CYCLE_COUNT")
        .and_then(|v| v.parse::<i64>().ok())
        .filter(|&c| c > 0);
    let tech = map
        .get("POWER_SUPPLY_TECHNOLOGY")
        .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("Unknown"))
        .map(|s| s.to_string());
    Some(BatteryItem {
        name,
        percent,
        status: BatteryStatus::parse_linux(map.get("POWER_SUPPLY_STATUS").copied()),
        cycle,
        tech,
    })
}

/// Parses macOS `pmset -g batt` output.
pub fn parse_darwin_pmset(raw: &str) -> Vec<BatteryItem> {
    let mut out = Vec::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if !trimmed.starts_with('-') {
            continue;
        }
        let body = trimmed.trim_start_matches('-').trim();
        let (head, rest) = match body.split_once('\t') {
            Some(parts) => parts,
            None => continue,
        };
        let name = head.split('(').next().unwrap_or(head).trim();
        let mut fields = rest.split(';').map(str::trim);
        let pct_str = fields.next().unwrap_or("");
        let percent = pct_str
            .trim_end_matches('%')
            .trim()
            .parse::<i64>()
            .ok()
            .map(|v| v.clamp(0, 100));
        let state_str = fields.next().unwrap_or("").to_ascii_lowercase();
        let status = if state_str.contains("charged") || state_str == "finishing charge" {
            BatteryStatus::Full
        } else if state_str.contains("discharging") {
            BatteryStatus::Discharging
        } else if state_str.contains("not charging") || state_str.contains("ac attached") {
            BatteryStatus::NotCharging
        } else if state_str.contains("charging") {
            BatteryStatus::Charging
        } else {
            BatteryStatus::Unknown
        };
        if percent.is_some() {
            out.push(BatteryItem {
                name: if name.is_empty() {
                    "Battery".to_string()
                } else {
                    name.to_string()
                },
                percent,
                status,
                cycle: None,
                tech: None,
            });
        }
    }
    out
}

/// Parses Windows `Win32_Battery` JSON output.
pub fn parse_windows_batteries(raw: &str) -> Vec<BatteryItem> {
    let trimmed = raw.trim_start_matches('\u{FEFF}').trim();
    if trimmed.is_empty() {
        return Vec::new();
    }
    let Ok(val) = serde_json::from_str::<Value>(trimmed) else {
        return Vec::new();
    };
    let items: Vec<&Value> = match &val {
        Value::Array(arr) => arr.iter().collect(),
        Value::Object(_) => vec![&val],
        _ => return Vec::new(),
    };
    items
        .into_iter()
        .filter_map(|b| {
            let pct = b["EstimatedChargeRemaining"]
                .as_i64()
                .map(|v| v.clamp(0, 100))?;
            // Per CIM Win32_Battery.BatteryStatus: 1 = Other (discharging), 2 = Unknown,
            // 3 = Fully Charged, 4 = Low, 5 = Critical, 6..=9 = Charging variants,
            // 10 = Undefined, 11 = Partially Charged.
            let status = match b["BatteryStatus"].as_i64().unwrap_or(0) {
                1 => BatteryStatus::Discharging,
                3 => BatteryStatus::Full,
                4 => BatteryStatus::Low,
                5 => BatteryStatus::Critical,
                6..=9 => BatteryStatus::Charging,
                11 => BatteryStatus::PartiallyCharged,
                _ => BatteryStatus::Unknown,
            };
            let name = b["Name"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("Battery")
                .to_string();
            Some(BatteryItem {
                name,
                percent: Some(pct),
                status,
                cycle: None,
                tech: None,
            })
        })
        .collect()
}

pub fn summarize(batteries: &[BatteryItem]) -> (usize, Option<f64>, Option<BatteryStatus>) {
    let count = batteries.len();
    let primary = batteries.first();
    let pct = primary.and_then(|b| b.percent).map(|v| v as f64);
    let status = primary.map(|b| b.status);
    (count, pct, status)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_linux_power_supply_and_skips_ac_adapter() {
        let raw = "\
POWER_SUPPLY_NAME=AC
POWER_SUPPLY_TYPE=Mains
POWER_SUPPLY_ONLINE=1

POWER_SUPPLY_NAME=BAT0
POWER_SUPPLY_TYPE=Battery
POWER_SUPPLY_STATUS=Discharging
POWER_SUPPLY_CAPACITY=73
POWER_SUPPLY_TECHNOLOGY=Li-poly
POWER_SUPPLY_CYCLE_COUNT=142
POWER_SUPPLY_MODEL_NAME=L19C4PF7
";
        let bats = parse_linux_batteries(raw);
        assert_eq!(bats.len(), 1);
        assert_eq!(bats[0].name, "L19C4PF7");
        assert_eq!(bats[0].percent, Some(73));
        assert_eq!(bats[0].status, BatteryStatus::Discharging);
        assert_eq!(bats[0].cycle, Some(142));
        assert_eq!(bats[0].tech.as_deref(), Some("Li-poly"));
    }

    #[test]
    fn parses_darwin_pmset_output() {
        let raw = "\
Now drawing from 'Battery Power'
 -InternalBattery-0 (id=123456)\t87%; discharging; 5:12 remaining present: true
 -InternalBattery-1 (id=123457)\t80%; AC attached; not charging present: true
";
        let bats = parse_darwin_pmset(raw);
        assert_eq!(bats.len(), 2);
        assert_eq!(bats[0].name, "InternalBattery-0");
        assert_eq!(bats[0].percent, Some(87));
        assert_eq!(bats[0].status, BatteryStatus::Discharging);
        assert_eq!(bats[1].name, "InternalBattery-1");
        assert_eq!(bats[1].percent, Some(80));
        assert_eq!(bats[1].status, BatteryStatus::NotCharging);
    }

    #[test]
    fn parses_windows_wmi_battery() {
        let raw = "\u{FEFF}{\"Name\":\"Primary\",\"EstimatedChargeRemaining\":100,\"BatteryStatus\":3}";
        let bats = parse_windows_batteries(raw);
        assert_eq!(bats.len(), 1);
        assert_eq!(bats[0].name, "Primary");
        assert_eq!(bats[0].percent, Some(100));
        assert_eq!(bats[0].status, BatteryStatus::Full);

        let states = r#"[
            {"Name":"A","EstimatedChargeRemaining":12,"BatteryStatus":4},
            {"Name":"B","EstimatedChargeRemaining":4,"BatteryStatus":5},
            {"Name":"C","EstimatedChargeRemaining":62,"BatteryStatus":11},
            {"Name":"D","EstimatedChargeRemaining":50,"BatteryStatus":1}
        ]"#;
        let parsed = parse_windows_batteries(states);
        assert_eq!(parsed.len(), 4);
        assert_eq!(parsed[0].status, BatteryStatus::Low);
        assert_eq!(parsed[1].status, BatteryStatus::Critical);
        assert_eq!(parsed[2].status, BatteryStatus::PartiallyCharged);
        assert_eq!(parsed[3].status, BatteryStatus::Discharging);
    }

    #[cfg(unix)]
    #[test]
    fn linux_battery_cmd_exits_zero_on_empty_and_populated_dirs() {
        use std::os::unix::fs::PermissionsExt;

        let base = std::env::temp_dir().join(format!("sbm-bat-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        std::fs::create_dir_all(&base).expect("create temp dir");
        let root = base.to_str().expect("utf8 temp path");
        let no_wsl = base.join("no-wsl");
        let no_wsl_s = no_wsl.to_str().expect("utf8 path");
        let rewrite = |tmpl: &str| {
            tmpl.replace("/sys/class/power_supply", root)
                .replace("/proc/sys/fs/binfmt_misc", no_wsl_s)
                .replace("/mnt/c", no_wsl_s)
                .replace(" /c;", &format!(" {no_wsl_s};"))
                .replace("/run/WSL", no_wsl_s)
        };

        for cmd_tmpl in [LINUX_BATTERY_CMD, LIVE_BATTERY_CMD] {
            let cmd = rewrite(cmd_tmpl);
            let out = std::process::Command::new("sh")
                .env("PATH", "/usr/bin:/bin")
                .args(["-c", &cmd])
                .output()
                .expect("run sh");
            assert!(out.status.success(), "empty dir failed: {cmd} -> {out:?}");
            assert!(out.stdout.is_empty(), "expected empty stdout on empty dir");
        }

        let bat_dir = base.join("BAT0");
        std::fs::create_dir_all(&bat_dir).expect("create BAT0");
        let uevent = bat_dir.join("uevent");
        std::fs::write(&uevent, "POWER_SUPPLY_CAPACITY=80\n").expect("write uevent");
        for cmd_tmpl in [LINUX_BATTERY_CMD, LIVE_BATTERY_CMD] {
            let cmd = rewrite(cmd_tmpl);
            let out = std::process::Command::new("sh")
                .env("PATH", "/usr/bin:/bin")
                .args(["-c", &cmd])
                .output()
                .expect("run sh");
            assert!(out.status.success(), "readable file failed: {cmd} -> {out:?}");
            assert!(String::from_utf8_lossy(&out.stdout).contains("POWER_SUPPLY_CAPACITY=80"));
        }

        std::fs::set_permissions(&uevent, std::fs::Permissions::from_mode(0o000))
            .expect("chmod 000");
        for cmd_tmpl in [LINUX_BATTERY_CMD, LIVE_BATTERY_CMD] {
            let cmd = rewrite(cmd_tmpl);
            let out = std::process::Command::new("sh")
                .env("PATH", "/usr/bin:/bin")
                .args(["-c", &cmd])
                .output()
                .expect("run sh");
            assert!(out.status.success(), "unreadable file failed: {cmd} -> {out:?}");
        }
        let _ = std::fs::set_permissions(&uevent, std::fs::Permissions::from_mode(0o644));
        let _ = std::fs::remove_dir_all(&base);
    }

    #[cfg(unix)]
    #[test]
    fn wsl_fallback_recovers_from_dead_interop_socket() {
        use std::os::unix::fs::PermissionsExt;
        use std::os::unix::net::UnixListener;

        let base = std::env::temp_dir().join(format!("sbm_bw_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let ps_dir = base.join("ps");
        let binfmt = base.join("bf");
        let wsl_run = base.join("r");
        let ps_bin_dir = base.join("mntc/Windows/System32/WindowsPowerShell/v1.0");
        std::fs::create_dir_all(&ps_dir).unwrap();
        std::fs::create_dir_all(&binfmt).unwrap();
        std::fs::create_dir_all(&wsl_run).unwrap();
        std::fs::create_dir_all(&ps_bin_dir).unwrap();
        std::fs::write(binfmt.join("WSLInterop"), "enabled\n").unwrap();

        let dead_sock = wsl_run.join("1_interop");
        let live_sock = wsl_run.join("2_interop");
        let _l1 = UnixListener::bind(&dead_sock).unwrap();
        let _l2 = UnixListener::bind(&live_sock).unwrap();

        let stub_ps = ps_bin_dir.join("powershell.exe");
        std::fs::write(
            &stub_ps,
            format!(
                "#!/bin/sh\nif [ \"${{WSL_INTEROP:-}}\" = \"{}\" ]; then printf '%s\\n' '{{\"Name\":\"WSL-BAT\",\"EstimatedChargeRemaining\":91,\"BatteryStatus\":6}}'; exit 0; fi\nexit 1\n",
                live_sock.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&stub_ps, std::fs::Permissions::from_mode(0o755)).unwrap();

        let cmd = LINUX_BATTERY_CMD
            .replace("/sys/class/power_supply", ps_dir.to_str().unwrap())
            .replace("/proc/sys/fs/binfmt_misc", binfmt.to_str().unwrap())
            .replace("/mnt/c", base.join("mntc").to_str().unwrap())
            .replace("/run/WSL", wsl_run.to_str().unwrap());

        let out = std::process::Command::new("/bin/sh")
            .env("PATH", "/usr/bin:/bin")
            .env("WSL_INTEROP", dead_sock.to_str().unwrap())
            .args(["-c", &cmd])
            .output()
            .expect("run sh");
        assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
        let bats = parse_windows_batteries(&String::from_utf8_lossy(&out.stdout));
        assert_eq!(bats.len(), 1);
        assert_eq!(bats[0].name, "WSL-BAT");
        assert_eq!(bats[0].percent, Some(91));
        assert_eq!(bats[0].status, BatteryStatus::Charging);

        // When every PowerShell attempt fails, propagate non-zero status so
        // callers do not overwrite cached metrics with an empty battery list.
        std::fs::write(&stub_ps, "#!/bin/sh\nexit 42\n").unwrap();
        let failed = std::process::Command::new("/bin/sh")
            .env("PATH", "/usr/bin:/bin")
            .env("WSL_INTEROP", dead_sock.to_str().unwrap())
            .args(["-c", &cmd])
            .output()
            .expect("run sh");
        let _ = std::fs::remove_dir_all(&base);
        assert_eq!(failed.status.code(), Some(42));
        assert!(failed.stdout.is_empty());
    }

    #[cfg(unix)]
    #[test]
    fn posix_battery_commands_parse_cleanly_under_sh_and_fit_probe_limit() {
        const MAX_CMD_LEN: usize = 4096;
        for (name, cmd) in [
            ("LINUX_BATTERY_CMD", LINUX_BATTERY_CMD),
            ("DARWIN_BATTERY_CMD", DARWIN_BATTERY_CMD),
            ("WINDOWS_BATTERY_CMD", WINDOWS_BATTERY_CMD),
            ("LIVE_BATTERY_CMD", LIVE_BATTERY_CMD),
        ] {
            assert!(
                cmd.len() <= MAX_CMD_LEN,
                "{name} length {} exceeds MAX_CMD_LEN ({MAX_CMD_LEN})",
                cmd.len()
            );
        }
        for (name, cmd) in [
            ("LINUX_BATTERY_CMD", LINUX_BATTERY_CMD),
            ("DARWIN_BATTERY_CMD", DARWIN_BATTERY_CMD),
            ("LIVE_BATTERY_CMD", LIVE_BATTERY_CMD),
        ] {
            let status = std::process::Command::new("/bin/sh")
                .args(["-n", "-c", cmd])
                .status()
                .expect("spawn /bin/sh");
            assert!(status.success(), "{name} failed `/bin/sh -n` syntax check");
        }
    }
}
