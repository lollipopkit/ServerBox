//! Pure hardware sensor parsers (`lm-sensors`/sysfs on Linux, WMI thermal zones
//! and `Win32_TemperatureProbe` on Windows/WSL2).
//!
//! Zero host crate dependencies and zero `regex` dependency.

use serde::{Deserialize, Serialize};
use serde_json::Value;

macro_rules! linux_sysfs_fallback {
    () => {
        r#"_r1(){ _x=""; { read -r _x < "$1" || [ -n "$_x" ]; } 2>/dev/null; }; _lb(){ _r1 "${1}_label"; lbl="$_x"; [ -n "$lbl" ] || lbl="${1##*/}"; }; _sn(){ sign='+'; n="$1"; case "$n" in -*) sign='-'; n="${n#-}";; esac; _z=${n%%[!0]*}; n=${n#"$_z"}; [ -n "$n" ] || n=0; }; for d in /sys/class/hwmon/hwmon*; do [ -d "$d" ] || continue; _r1 "$d/name"; name="$_x"; [ -n "$name" ] || name="${d##*/}"; blk=""; for f in "$d"/temp*_input; do [ -r "$f" ] && _r1 "$f" || continue; case "${_x#-}" in ''|*[!0-9]*) continue;; esac; _sn "$_x"; _lb "${f%_input}"; blk="${blk}${lbl}: ${sign}$((n/1000)).$(((n%1000)/100))°C
"; done; for f in "$d"/fan*_input; do [ -r "$f" ] && _r1 "$f" || continue; case "$_x" in ''|*[!0-9]*) continue;; esac; _sn "$_x"; _lb "${f%_input}"; blk="${blk}${lbl}: ${n} RPM
"; done; for f in "$d"/in*_input; do [ -r "$f" ] && _r1 "$f" || continue; case "${_x#-}" in ''|*[!0-9]*) continue;; esac; _sn "$_x"; _lb "${f%_input}"; mv=$(( (n%1000)/10 )); [ "$mv" -lt 10 ] && mv="0$mv"; blk="${blk}${lbl}: ${sign}$((n/1000)).${mv} V
"; done; seen_p="|"; for f in "$d"/power*_average "$d"/power*_input; do [ -r "$f" ] || continue; base="${f%_average}"; base="${base%_input}"; case "$seen_p" in *"|${base}|"*) continue;; esac; _r1 "$f" || continue; case "$_x" in ''|*[!0-9]*) continue;; esac; _sn "$_x"; seen_p="${seen_p}${base}|"; _lb "$base"; mw=$(( (n%1000000)/10000 )); [ "$mw" -lt 10 ] && mw="0$mw"; blk="${blk}${lbl}: $((n/1000000)).${mw} W
"; done; if [ -n "$blk" ]; then found=1; printf '%s\nAdapter: sysfs\n%s\n' "$name" "$blk"; fi; done; if [ "$found" -eq 0 ]; then for z in /sys/class/thermal/thermal_zone*; do [ -r "$z/temp" ] && _r1 "$z/temp" || continue; case "${_x#-}" in ''|*[!0-9]*) continue;; esac; _sn "$_x"; _r1 "$z/type"; t="$_x"; [ -n "$t" ] || t="${z##*/}"; found=1; printf '%s\nAdapter: thermal\ntemp1: %s%d.%d°C\n\n' "$t" "$sign" "$((n/1000))" "$(((n%1000)/100))"; done; fi"#
    };
}

macro_rules! ps_sensors_expr {
    () => {
        r#"@(Get-CimInstance Win32_PerfFormattedData_Counters_ThermalZoneInformation -ErrorAction SilentlyContinue | Select-Object Name,HighPrecisionTemperature,Temperature) + @(Get-CimInstance -Namespace root/wmi MSAcpi_ThermalZoneTemperature -ErrorAction SilentlyContinue | Select-Object InstanceName,CurrentTemperature) + @(Get-CimInstance Win32_TemperatureProbe -ErrorAction SilentlyContinue | Select-Object Name,CurrentReading) | ConvertTo-Json -Compress"#
    };
}

macro_rules! wsl_ps_sensors_fallback {
    () => {
        concat!(
            r#"if [ "$found" -eq 0 ] && { grep -qx enabled /proc/sys/fs/binfmt_misc/WSLInterop /proc/sys/fs/binfmt_misc/WSLInterop-late 2>/dev/null || command -v powershell.exe >/dev/null 2>&1 || command -v pwsh.exe >/dev/null 2>&1; }; then _ps=$(command -v powershell.exe 2>/dev/null || command -v pwsh.exe 2>/dev/null || true); for _d in /mnt/c /c; do [ -n "$_ps" ] || [ ! -x "$_d/Windows/System32/WindowsPowerShell/v1.0/powershell.exe" ] || _ps="$_d/Windows/System32/WindowsPowerShell/v1.0/powershell.exe"; done; if [ -n "$_ps" ]; then _pc='"#,
            ps_sensors_expr!(),
            r#"'; _rw(){ "$_ps" -NoProfile -NonInteractive -InputFormat None -Command "$_pc" </dev/null 2>/dev/null; }; if [ ! -S "${WSL_INTEROP:-}" ] && [ -d /run/WSL ]; then _ws=$(ls -dt /run/WSL/*_interop 2>/dev/null | head -n 1); [ -S "$_ws" ] && WSL_INTEROP="$_ws" && export WSL_INTEROP; fi; _pw=$(_rw); _rc=$?; if [ "$_rc" -ne 0 ] && [ -d /run/WSL ]; then for _ws in $(ls -dt /run/WSL/*_interop 2>/dev/null | head -n 3); do [ -S "$_ws" ] && [ "$_ws" != "${WSL_INTEROP:-}" ] || continue; if _pw=$(WSL_INTEROP="$_ws"; export WSL_INTEROP; _rw); then _rc=0; break; fi; done; fi; if [ "$_rc" -eq 0 ]; then [ -z "$_pw" ] || printf '%s\n' "$_pw"; else exit "$_rc"; fi; fi; fi"#,
        )
    };
}

pub const LINUX_SENSORS_CMD: &str = concat!(
    r#"(if command -v sensors >/dev/null 2>&1; then out=$(LC_ALL=C sensors 2>/dev/null); case "$out" in *Adapter:*) printf '%s\n' "$out"; exit 0;; esac; fi; found=0; "#,
    linux_sysfs_fallback!(),
    r#"; "#,
    wsl_ps_sensors_fallback!(),
    r#")"#,
);
pub const WINDOWS_SENSORS_CMD: &str = concat!(
    r#"powershell -NoProfile -NonInteractive -InputFormat None -Command ""#,
    ps_sensors_expr!(),
    r#"""#,
);
/// Single-RTT POSIX shell command for live refresh: tries `lm-sensors`, falls
/// back to Linux sysfs (`/sys/class/hwmon` / `/sys/class/thermal`), and if
/// nothing was found (e.g. Windows/WSL2 with empty sysfs) tries `powershell.exe`.
pub const LIVE_SENSORS_CMD: &str = concat!(
    r#"(if command -v sensors >/dev/null 2>&1; then out=$(LC_ALL=C sensors 2>/dev/null); case "$out" in *Adapter:*) printf '%s\n' "$out"; exit 0;; esac; fi; "#,
    r#"found=0; if [ -d /sys/class/hwmon ] || [ -d /sys/class/thermal ]; then "#,
    linux_sysfs_fallback!(),
    r#"; fi; "#,
    wsl_ps_sensors_fallback!(),
    r#")"#,
);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SensorKind {
    Temp,
    Fan,
    Voltage,
    Power,
    Other,
}

impl SensorKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Temp => "temp",
            Self::Fan => "fan",
            Self::Voltage => "voltage",
            Self::Power => "power",
            Self::Other => "other",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SensorReading {
    pub label: String,
    pub raw_value: String,
    pub kind: SensorKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub celsius: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub numeric: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SensorChip {
    pub device: String,
    pub adapter: String,
    pub readings: Vec<SensorReading>,
}

/// Parses Linux `lm-sensors` (`sensors`) text output into structured chips.
///
/// Format: blank-line separated blocks where line 0 is the chip name, line 1
/// starts with `Adapter:`, and lines 2.. are `label: value` readings.
pub fn parse_lm_sensors(raw: &str) -> Vec<SensorChip> {
    let normalized = raw.replace("\r\n", "\n").replace('\r', "\n");
    let mut groups: Vec<Vec<&str>> = Vec::new();
    let mut current: Vec<&str> = Vec::new();
    for line in normalized.lines() {
        if line.trim().is_empty() {
            if !current.is_empty() {
                groups.push(std::mem::take(&mut current));
            }
        } else {
            current.push(line);
        }
    }
    if !current.is_empty() {
        groups.push(current);
    }

    groups
        .into_iter()
        .filter(|lines| lines.len() >= 3 && lines[1].trim_start().starts_with("Adapter:"))
        .map(|lines| {
            let adapter = lines[1]
                .split_once(':')
                .map(|(_, v)| v.trim())
                .unwrap_or("")
                .to_string();
            let mut readings = Vec::new();
            for line in &lines[2..] {
                let Some((label, val)) = line.split_once(':') else {
                    continue;
                };
                let label = label.trim();
                let raw_value = val.trim();
                if label.is_empty() || raw_value.is_empty() {
                    continue;
                }
                let (kind, celsius, numeric) = classify_reading(raw_value);
                readings.push(SensorReading {
                    label: label.to_string(),
                    raw_value: raw_value.to_string(),
                    kind,
                    celsius,
                    numeric,
                });
            }
            SensorChip {
                device: lines[0].trim().to_string(),
                adapter,
                readings,
            }
        })
        .filter(|c| !c.readings.is_empty())
        .collect()
}

/// Parses Windows WMI thermal JSON output from:
/// 1. `Win32_PerfFormattedData_Counters_ThermalZoneInformation`
///    (`HighPrecisionTemperature` in tenths of Kelvin, or `Temperature` in Kelvin)
/// 2. `root/wmi` `MSAcpi_ThermalZoneTemperature` (`CurrentTemperature` in tenths of Kelvin)
/// 3. `Win32_TemperatureProbe` (`CurrentReading` in tenths of degrees Celsius)
///
/// Prefers the first source tier with valid readings so elevated hosts do not
/// duplicate ACPI thermal zones across both `root/cimv2` and `root/wmi`.
pub fn parse_windows_probes(raw: &str) -> Vec<SensorChip> {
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
    let make_chip = |name: &str, celsius: f64| SensorChip {
        device: name.to_string(),
        adapter: "WMI".to_string(),
        readings: vec![SensorReading {
            label: "temp1".to_string(),
            raw_value: format!("{celsius:.1}°C"),
            kind: SensorKind::Temp,
            celsius: Some(celsius),
            numeric: Some(celsius),
        }],
    };
    let mut tz_chips = Vec::new();
    let mut acpi_chips = Vec::new();
    let mut probe_chips = Vec::new();
    for p in items {
        let Some(obj) = p.as_object() else {
            continue;
        };
        if obj.contains_key("HighPrecisionTemperature") || obj.contains_key("Temperature") {
            let celsius = obj
                .get("HighPrecisionTemperature")
                .and_then(Value::as_f64)
                .filter(|v| v.is_finite() && *v > 0.0)
                .map(|v| v / 10.0 - 273.15)
                .filter(|c| (-100.0..=300.0).contains(c))
                .or_else(|| {
                    obj.get("Temperature")
                        .and_then(Value::as_f64)
                        .filter(|v| v.is_finite() && *v > 0.0)
                        .map(|v| v - 273.15)
                        .filter(|c| (-100.0..=300.0).contains(c))
                });
            if let Some(c) = celsius {
                let name = obj
                    .get("Name")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("Thermal Zone");
                tz_chips.push(make_chip(name, c));
            }
            continue;
        }
        if obj.contains_key("CurrentTemperature") {
            let celsius = obj
                .get("CurrentTemperature")
                .and_then(Value::as_f64)
                .filter(|v| v.is_finite() && *v > 0.0)
                .map(|v| v / 10.0 - 273.15)
                .filter(|c| (-100.0..=300.0).contains(c));
            if let Some(c) = celsius {
                let name = obj
                    .get("InstanceName")
                    .or_else(|| obj.get("Name"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("Thermal Zone");
                acpi_chips.push(make_chip(name, c));
            }
            continue;
        }
        if let Some(reading) = obj.get("CurrentReading").and_then(Value::as_f64)
            && reading.is_finite()
        {
            // Per CIM Win32_TemperatureProbe.CurrentReading: tenths of degrees Celsius.
            let celsius = reading / 10.0;
            if (-100.0..=300.0).contains(&celsius) {
                let name = obj
                    .get("Name")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("Temperature Probe");
                probe_chips.push(make_chip(name, celsius));
            }
        }
    }
    if !tz_chips.is_empty() {
        tz_chips
    } else if !acpi_chips.is_empty() {
        acpi_chips
    } else {
        probe_chips
    }
}

/// Classifies a sensor value string and extracts the leading numeric reading.
///
/// Examples:
/// - `+45.2°C  (high = +80.0°C, crit = +100.0°C)` -> `(Temp, Some(45.2), Some(45.2))`
/// - `1240 RPM  (min =  600 RPM)` -> `(Fan, None, Some(1240.0))`
/// - `+3.31 V  (min =  +2.97 V, max =  +3.63 V)` -> `(Voltage, None, Some(3.31))`
/// - `18.42 W  (cap = 65.00 W)` -> `(Power, None, Some(18.42))`
pub fn classify_reading(raw_value: &str) -> (SensorKind, Option<f64>, Option<f64>) {
    let primary = raw_value.split('(').next().unwrap_or(raw_value).trim();
    let (num, unit) = split_leading_number(primary);
    let unit_trimmed = unit.trim();
    if unit_trimmed.starts_with("°C") || unit_trimmed == "C" || unit_trimmed.starts_with("C ") {
        let c = num.filter(|v| v.is_finite() && *v > -100.0 && *v < 300.0);
        return (SensorKind::Temp, c, c);
    }
    if unit_trimmed.starts_with("°F") || unit_trimmed == "F" {
        let c = num
            .filter(|v| v.is_finite())
            .map(|f| (f - 32.0) * 5.0 / 9.0)
            .filter(|v| *v > -100.0 && *v < 300.0);
        return (SensorKind::Temp, c, c);
    }
    let upper = unit_trimmed.to_ascii_uppercase();
    if upper.starts_with("RPM") {
        return (SensorKind::Fan, None, num);
    }
    if upper.starts_with("MV") || upper == "V" || upper.starts_with("V ") {
        return (SensorKind::Voltage, None, num);
    }
    if upper.starts_with("UW")
        || upper.starts_with("µW")
        || upper.starts_with("μW")
        || upper.starts_with("\u{039C}W")
        || upper.starts_with("MW")
        || upper == "W"
        || upper.starts_with("W ")
    {
        return (SensorKind::Power, None, num);
    }
    (SensorKind::Other, None, num)
}

fn split_leading_number(s: &str) -> (Option<f64>, &str) {
    let bytes = s.as_bytes();
    let mut i = 0;
    if i < bytes.len() && matches!(bytes[i], b'+' | b'-') {
        i += 1;
    }
    let mut saw_digit = false;
    let mut saw_dot = false;
    while i < bytes.len() {
        let b = bytes[i];
        if b.is_ascii_digit() {
            saw_digit = true;
            i += 1;
        } else if b == b'.' && !saw_dot {
            saw_dot = true;
            i += 1;
        } else {
            break;
        }
    }
    if !saw_digit {
        return (None, s);
    }
    let num = s[..i].parse::<f64>().ok().filter(|v| v.is_finite());
    (num, &s[i..])
}

/// Computes `(chip_count, total_readings, hottest_celsius, hottest_label)`.
pub fn summarize(chips: &[SensorChip]) -> (usize, usize, Option<f64>, Option<String>) {
    let mut readings = 0usize;
    let mut max_c: Option<f64> = None;
    let mut max_label: Option<String> = None;
    for chip in chips {
        for r in &chip.readings {
            readings += 1;
            if let Some(c) = r.celsius
                && max_c.is_none_or(|m| c > m)
            {
                max_c = Some(c);
                max_label = Some(format!("{} · {}", chip.device, r.label));
            }
        }
    }
    (chips.len(), readings, max_c, max_label)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_linux_lm_sensors_blocks_and_ignores_no_sensors_stderr() {
        let raw = "\
No sensors found!
Make sure you loaded all the kernel drivers you need.
Try sensors-detect to find out which these are.

coretemp-isa-0000
Adapter: ISA adapter
Package id 0:  +52.0°C  (high = +80.0°C, crit = +100.0°C)
Core 0:        +48.5°C  (high = +80.0°C, crit = +100.0°C)

nct6775-isa-0290
Adapter: ISA adapter
fan1:         1240 RPM  (min =  600 RPM)
in0:          +0.88 V  (min =  +0.00 V, max =  +1.74 V)
PPT:          24.50 W  (cap = 65.00 W)
";
        let chips = parse_lm_sensors(raw);
        assert_eq!(chips.len(), 2);
        assert_eq!(chips[0].device, "coretemp-isa-0000");
        assert_eq!(chips[0].readings[0].kind, SensorKind::Temp);
        assert_eq!(chips[0].readings[0].celsius, Some(52.0));
        assert_eq!(chips[1].readings[0].kind, SensorKind::Fan);
        assert_eq!(chips[1].readings[0].numeric, Some(1240.0));
        assert_eq!(chips[1].readings[1].kind, SensorKind::Voltage);
        assert_eq!(chips[1].readings[2].kind, SensorKind::Power);

        let (cc, rc, max_c, label) = summarize(&chips);
        assert_eq!(cc, 2);
        assert_eq!(rc, 5);
        assert_eq!(max_c, Some(52.0));
        assert_eq!(label.as_deref(), Some("coretemp-isa-0000 · Package id 0"));
    }

    #[test]
    fn parses_sysfs_and_thermal_fallback_blocks() {
        let raw = "\
coretemp
Adapter: sysfs
Package id 0: +53.0°C
Core 0: +48.5°C

nct6775
Adapter: sysfs
fan1: 1240 RPM
in0: +1.05 V
power1: 15.08 W

x86_pkg_temp
Adapter: thermal
temp1: +54.0°C
";
        let chips = parse_lm_sensors(raw);
        assert_eq!(chips.len(), 3);
        assert_eq!(chips[0].device, "coretemp");
        assert_eq!(chips[0].readings[0].celsius, Some(53.0));
        assert_eq!(chips[1].readings[0].kind, SensorKind::Fan);
        assert_eq!(chips[1].readings[1].kind, SensorKind::Voltage);
        assert_eq!(chips[1].readings[2].kind, SensorKind::Power);
        assert_eq!(chips[2].device, "x86_pkg_temp");
        assert_eq!(chips[2].readings[0].celsius, Some(54.0));
    }

    #[cfg(unix)]
    #[test]
    fn sysfs_shell_fallback_handles_leading_zeros_negative_values_and_unreadable_power_average() {
        use std::fs;
        use std::os::unix::fs::PermissionsExt;
        use std::process::Command;

        let dir = std::env::temp_dir().join(format!(
            "sbm_sensors_sysfs_test_{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        let hwmon0 = dir.join("hwmon/hwmon0");
        fs::create_dir_all(&hwmon0).unwrap();
        fs::write(hwmon0.join("name"), "coretemp\n").unwrap();
        // Leading-zero value `08500` would crash POSIX sh arithmetic if parsed as octal.
        fs::write(hwmon0.join("temp1_input"), "08500\n").unwrap();
        fs::write(hwmon0.join("temp1_label"), "Package id 0\n").unwrap();
        fs::write(hwmon0.join("temp2_input"), "-05200\n").unwrap();
        fs::write(hwmon0.join("fan1_input"), "0950\n").unwrap();
        fs::write(hwmon0.join("in0_input"), "-0850\n").unwrap();
        // Empty/non-numeric power1_average must not mask readable power1_input.
        fs::write(hwmon0.join("power1_average"), "").unwrap();
        fs::set_permissions(hwmon0.join("power1_average"), fs::Permissions::from_mode(0o444))
            .unwrap();
        fs::write(hwmon0.join("power1_input"), "09500000\n").unwrap();

        let script = format!(
            "found=0; {}",
            linux_sysfs_fallback!()
                .replace("/sys/class/hwmon", &dir.join("hwmon").display().to_string())
                .replace("/sys/class/thermal", &dir.join("thermal").display().to_string())
        );
        let out = Command::new("sh").args(["-c", &script]).output().unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
        let stdout = String::from_utf8_lossy(&out.stdout);
        let chips = parse_lm_sensors(&stdout);
        assert_eq!(chips.len(), 1, "raw output:\n{stdout}");
        let readings = &chips[0].readings;
        assert!(readings.iter().any(|r| r.label == "Package id 0" && r.celsius == Some(8.5)));
        assert!(readings.iter().any(|r| r.label == "temp2" && r.celsius == Some(-5.2)));
        assert!(readings.iter().any(|r| r.kind == SensorKind::Fan && r.numeric == Some(950.0)));
        assert!(readings.iter().any(|r| r.kind == SensorKind::Voltage && r.numeric == Some(-0.85)));
        assert!(readings.iter().any(|r| r.kind == SensorKind::Power && r.numeric == Some(9.5)));
    }

    #[test]
    fn parses_windows_wmi_temperature_probes() {
        // Win32_PerfFormattedData_Counters_ThermalZoneInformation (tenths of Kelvin / Kelvin)
        // takes precedence over duplicated MSAcpi_ThermalZoneTemperature records.
        let tz_raw = "\u{FEFF}[\
            {\"Name\":\"\\\\_TZ.THRM\",\"HighPrecisionTemperature\":3182,\"Temperature\":318},\
            {\"Name\":\"\\\\_TZ.TZ01\",\"HighPrecisionTemperature\":0,\"Temperature\":310},\
            {\"Name\":\"\\\\_TZ.BAD\",\"HighPrecisionTemperature\":0,\"Temperature\":0},\
            {\"InstanceName\":\"ACPI\\\\ThermalZone\\\\THRM_0\",\"CurrentTemperature\":3182}\
        ]";
        let tz_chips = parse_windows_probes(tz_raw);
        assert_eq!(tz_chips.len(), 2);
        assert_eq!(tz_chips[0].device, "\\_TZ.THRM");
        assert!((tz_chips[0].readings[0].celsius.unwrap() - 45.05).abs() < 0.05);
        assert_eq!(tz_chips[1].device, "\\_TZ.TZ01");
        assert!((tz_chips[1].readings[0].celsius.unwrap() - 36.85).abs() < 0.05);

        // MSAcpi_ThermalZoneTemperature fallback (tenths of Kelvin).
        let acpi_raw = r#"[{"InstanceName":"ACPI\\ThermalZone\\TZ00_0","CurrentTemperature":3202},{"InstanceName":"Zero","CurrentTemperature":0}]"#;
        let acpi_chips = parse_windows_probes(acpi_raw);
        assert_eq!(acpi_chips.len(), 1);
        assert_eq!(acpi_chips[0].device, "ACPI\\ThermalZone\\TZ00_0");
        assert!((acpi_chips[0].readings[0].celsius.unwrap() - 47.05).abs() < 0.05);

        // Win32_TemperatureProbe.CurrentReading is tenths of degrees Celsius.
        let probe_raw = "\u{FEFF}[{\"Name\":\"System Board\",\"CurrentReading\":450},{\"Name\":\"OutOfRange\",\"CurrentReading\":4000},{\"Name\":\"Null\",\"CurrentReading\":null}]";
        let probe_chips = parse_windows_probes(probe_raw);
        assert_eq!(probe_chips.len(), 1);
        assert_eq!(probe_chips[0].device, "System Board");
        assert!((probe_chips[0].readings[0].celsius.unwrap() - 45.0).abs() < 0.01);
    }

    #[test]
    fn classifies_unicode_microwatts_as_power() {
        assert_eq!(classify_reading("500 µW"), (SensorKind::Power, None, Some(500.0)));
        assert_eq!(classify_reading("750 μW"), (SensorKind::Power, None, Some(750.0)));
        assert_eq!(classify_reading("250 µw"), (SensorKind::Power, None, Some(250.0)));
        assert_eq!(classify_reading("100 μw"), (SensorKind::Power, None, Some(100.0)));
        assert_eq!(classify_reading("120 uW"), (SensorKind::Power, None, Some(120.0)));
        assert_eq!(classify_reading("300 \u{039C}W"), (SensorKind::Power, None, Some(300.0)));
        assert_eq!(classify_reading("300 \u{039C}w"), (SensorKind::Power, None, Some(300.0)));
    }

    #[cfg(unix)]
    #[test]
    fn posix_sensors_commands_parse_cleanly_under_sh_and_fit_probe_limit() {
        const MAX_CMD_LEN: usize = 4096;
        for (name, cmd) in [
            ("LINUX_SENSORS_CMD", LINUX_SENSORS_CMD),
            ("WINDOWS_SENSORS_CMD", WINDOWS_SENSORS_CMD),
            ("LIVE_SENSORS_CMD", LIVE_SENSORS_CMD),
        ] {
            assert!(
                cmd.len() <= MAX_CMD_LEN,
                "{name} length {} exceeds MAX_CMD_LEN ({MAX_CMD_LEN})",
                cmd.len()
            );
        }
        for (name, cmd) in [
            ("LINUX_SENSORS_CMD", LINUX_SENSORS_CMD),
            ("LIVE_SENSORS_CMD", LIVE_SENSORS_CMD),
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

        let base = std::env::temp_dir().join(format!("sbm_sw_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let empty_dir = base.join("empty");
        let binfmt = base.join("bf");
        let wsl_run = base.join("r");
        let stub_bin = base.join("bin");
        let ps_bin_dir = base.join("mntc/Windows/System32/WindowsPowerShell/v1.0");
        std::fs::create_dir_all(&empty_dir).unwrap();
        std::fs::create_dir_all(&binfmt).unwrap();
        std::fs::create_dir_all(&wsl_run).unwrap();
        std::fs::create_dir_all(&stub_bin).unwrap();
        std::fs::create_dir_all(&ps_bin_dir).unwrap();
        std::fs::write(binfmt.join("WSLInterop"), "enabled\n").unwrap();
        // Shadow any host `sensors` binary so the test deterministically reaches
        // the WSL PowerShell fallback on Linux machines with lm-sensors.
        let stub_sensors = stub_bin.join("sensors");
        std::fs::write(&stub_sensors, "#!/bin/sh\nexit 1\n").unwrap();
        std::fs::set_permissions(&stub_sensors, std::fs::Permissions::from_mode(0o755)).unwrap();

        let dead_sock = wsl_run.join("1_interop");
        let live_sock = wsl_run.join("2_interop");
        let _l1 = UnixListener::bind(&dead_sock).unwrap();
        let _l2 = UnixListener::bind(&live_sock).unwrap();

        let stub_ps = ps_bin_dir.join("powershell.exe");
        std::fs::write(
            &stub_ps,
            format!(
                "#!/bin/sh\nif [ \"${{WSL_INTEROP:-}}\" = \"{}\" ]; then printf '%s\\n' '{{\"Name\":\"WSL Thermal\",\"HighPrecisionTemperature\":3182,\"Temperature\":318}}'; exit 0; fi\nexit 1\n",
                live_sock.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&stub_ps, std::fs::Permissions::from_mode(0o755)).unwrap();

        let cmd = LINUX_SENSORS_CMD
            .replace("/sys/class/hwmon", empty_dir.to_str().unwrap())
            .replace("/sys/class/thermal", empty_dir.to_str().unwrap())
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
        let chips = parse_windows_probes(&String::from_utf8_lossy(&out.stdout));
        assert_eq!(chips.len(), 1);
        assert_eq!(chips[0].device, "WSL Thermal");
        let c = chips[0].readings[0].celsius.unwrap();
        assert!((c - 45.05).abs() < 0.05);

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
}
