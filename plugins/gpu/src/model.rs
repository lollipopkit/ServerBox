//! Pure NVIDIA / AMD / Intel GPU parsers for the standalone `serverbox.gpu` plugin.
//!
//! Zero host crate dependencies and zero `regex` dependency.

use std::collections::HashMap;

use serde::{Deserialize, Serialize};
use serde_json::Value;

macro_rules! linux_nvidia_cmd {
    () => {
        "if command -v nvidia-smi >/dev/null 2>&1; then nvidia-smi -q -x 2>/dev/null; elif [ -x /usr/lib/wsl/lib/nvidia-smi ]; then /usr/lib/wsl/lib/nvidia-smi -q -x 2>/dev/null; fi"
    };
}

macro_rules! linux_drm_cmd {
    () => {
        r#"for card in /sys/class/drm/card[0-9]*; do card_name=${card##*/}; case "$card_name" in *-*) continue;; esac; device="$card/device"; [ -r "$device/vendor" ] || continue; vendor=$(cat "$device/vendor" 2>/dev/null); pci=$(basename "$(readlink -f "$device" 2>/dev/null)"); name=$(lspci -s "$pci" 2>/dev/null | sed 's/^[^ ]* [^:]*: //'); case "$vendor" in 0x1002) [ -n "$name" ] || name="AMD GPU"; printf '__SBM_GPU_BEGIN__\nvendor=amd\nid=%s\nname=%s\n' "$pci" "$name"; [ -r "$device/gpu_busy_percent" ] && printf 'usage=%s\n' "$(cat "$device/gpu_busy_percent" 2>/dev/null)"; for f in "$device"/hwmon/hwmon*/temp1_input; do [ -r "$f" ] && { printf 'temperature_millidegrees=%s\n' "$(cat "$f" 2>/dev/null)"; break; }; done; p=""; for f in "$device"/hwmon/hwmon*/power1_average "$device"/hwmon/hwmon*/power1_input; do [ -r "$f" ] && p=$(cat "$f" 2>/dev/null) && [ -n "$p" ] && { printf 'power_microwatts=%s\n' "$p"; break; }; done; for f in "$device"/hwmon/hwmon*/fan1_input; do [ -r "$f" ] && { printf 'fan_rpm=%s\n' "$(cat "$f" 2>/dev/null)"; break; }; done; [ -r "$device/mem_info_vram_used" ] && printf 'memory_used_bytes=%s\n' "$(cat "$device/mem_info_vram_used" 2>/dev/null)"; [ -r "$device/mem_info_vram_total" ] && printf 'memory_total_bytes=%s\n' "$(cat "$device/mem_info_vram_total" 2>/dev/null)"; printf '__SBM_GPU_END__\n';; 0x8086) command -v intel_gpu_top >/dev/null 2>&1 || continue; [ -n "$name" ] || name="Intel GPU"; printf '__SBM_GPU_BEGIN__\nvendor=intel\nid=%s\nname=%s\nsource=intel_gpu_top\n' "$pci" "$name"; timeout 3s intel_gpu_top -d "drm:/dev/dri/$card_name" -J -s 500 -o - 2>/dev/null || true; printf '\n__SBM_GPU_END__\n';; esac; done"#
    };
}

macro_rules! windows_nvidia_ps {
    () => {
        "if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) { nvidia-smi -q -x }"
    };
}

macro_rules! windows_amd_ps {
    () => {
        "if (Get-Command amd-smi -ErrorAction SilentlyContinue) { Write-Output '__SBM_AMD_STATIC_BEGIN__'; amd-smi static --asic --json; Write-Output '__SBM_AMD_STATIC_END__'; Write-Output '__SBM_AMD_METRIC_BEGIN__'; amd-smi metric --json; Write-Output '__SBM_AMD_METRIC_END__' }"
    };
}

macro_rules! windows_amd_standalone_ps {
    () => {
        // Uses Get-Variable/Set-Variable instead of `$` variables so the
        // double-quoted `-Command` stays intact even when wrapped by POSIX `sh -c`.
        "if (Get-Command amd-smi -ErrorAction SilentlyContinue) { Set-Variable ok 0; Write-Output '__SBM_AMD_STATIC_BEGIN__'; amd-smi static --asic --json; if ((Get-Variable LASTEXITCODE -ValueOnly -ErrorAction SilentlyContinue) -eq 0) { Set-Variable ok 1 }; Write-Output '__SBM_AMD_STATIC_END__'; Write-Output '__SBM_AMD_METRIC_BEGIN__'; amd-smi metric --json; if ((Get-Variable LASTEXITCODE -ValueOnly -ErrorAction SilentlyContinue) -eq 0) { Set-Variable ok 1 }; Write-Output '__SBM_AMD_METRIC_END__'; if ((Get-Variable ok -ValueOnly) -eq 0) { exit 1 } else { exit 0 } }"
    };
}

/// Linux NVIDIA probe (supports both standard `PATH` and WSL2 `/usr/lib/wsl/lib/nvidia-smi`).
pub const LINUX_NVIDIA_CMD: &str = linux_nvidia_cmd!();

/// Linux DRM probe for AMD sysfs and Intel `intel_gpu_top`.
pub const LINUX_DRM_CMD: &str = linux_drm_cmd!();

/// Single-RTT combined Linux/WSL live refresh script.
pub const LIVE_GPU_CMD: &str = concat!(
    "printf '__SBM_NV_BEGIN__\\n'; ",
    linux_nvidia_cmd!(),
    "; printf '\\n__SBM_NV_END__\\n'; ",
    linux_drm_cmd!(),
);

/// Windows NVIDIA probe (wrapped in PowerShell so Monitor `cmd /C` executes cleanly).
pub const WINDOWS_NVIDIA_CMD: &str = concat!(
    "powershell -NoProfile -NonInteractive -Command \"",
    windows_nvidia_ps!(),
    "\"",
);

/// Windows AMD probe (`amd-smi static --asic --json` for static names + `amd-smi metric --json` for live metrics).
/// Exits nonzero only when both `amd-smi` queries fail so the probe runner withholds publication on total failure.
pub const WINDOWS_AMD_CMD: &str = concat!(
    "powershell -NoProfile -NonInteractive -Command \"",
    windows_amd_standalone_ps!(),
    "\"",
);

/// Single-RTT combined Windows PowerShell live refresh command (NVIDIA + AMD).
pub const WINDOWS_LIVE_GPU_CMD: &str = concat!(
    "powershell -NoProfile -NonInteractive -Command \"Write-Output '__SBM_NV_BEGIN__'; ",
    windows_nvidia_ps!(),
    "; Write-Output '__SBM_NV_END__'; Write-Output '__SBM_AMD_BEGIN__'; ",
    windows_amd_ps!(),
    "; Write-Output '__SBM_AMD_END__'\"",
);

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GpuProcess {
    pub pid: i64,
    pub name: String,
    pub memory: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GpuMem {
    pub total: i64,
    pub used: i64,
    pub unit: String,
    #[serde(default)]
    pub processes: Vec<GpuProcess>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GpuItem {
    pub id: String,
    pub vendor: String,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub utilization: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub temperature: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub power: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub memory: Option<GpuMem>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fan_speed: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub clock_speed: Option<i64>,
}

fn parse_first_int(s: Option<&str>) -> Option<i64> {
    s.and_then(|s| s.split(' ').next())
        .and_then(|s| s.parse().ok())
}

fn first_power_field(parent: roxmltree::Node, tags: &[&str]) -> Option<String> {
    tags.iter().find_map(|tag| {
        let text = parent
            .children()
            .find(|c| c.has_tag_name(*tag))
            .and_then(|c| c.text())
            .map(str::trim)?;
        if text.is_empty()
            || text.eq_ignore_ascii_case("N/A")
            || text.eq_ignore_ascii_case("[N/A]")
            || text.eq_ignore_ascii_case("Not Supported")
            || text.eq_ignore_ascii_case("[Not Supported]")
        {
            None
        } else {
            Some(text.to_string())
        }
    })
}

/// Parses `nvidia-smi -q -x` XML output.
pub fn parse_nvidia_xml(raw: &str) -> Vec<GpuItem> {
    let cleaned: String = raw
        .lines()
        .filter(|l| !l.trim_start().starts_with("<!DOCTYPE"))
        .collect::<Vec<_>>()
        .join("\n");
    let Ok(doc) = roxmltree::Document::parse(cleaned.trim_start()) else {
        return Vec::new();
    };

    doc.descendants()
        .filter(|n| n.has_tag_name("gpu"))
        .enumerate()
        .filter_map(|(index, gpu)| {
            let child_text = |parent: roxmltree::Node, tag: &str| -> Option<String> {
                parent
                    .children()
                    .find(|c| c.has_tag_name(tag))
                    .map(|c| c.text().unwrap_or("").trim().to_string())
            };
            let name = child_text(gpu, "product_name").filter(|s| !s.is_empty())?;
            let temp = gpu
                .children()
                .find(|c| c.has_tag_name("temperature"))
                .and_then(|t| child_text(t, "gpu_temp"));

            let power = gpu
                .children()
                .find(|c| c.has_tag_name("gpu_power_readings"))
                .or_else(|| gpu.children().find(|c| c.has_tag_name("power_readings")));
            let power_draw = power.and_then(|p| {
                first_power_field(p, &["average_power_draw", "instant_power_draw", "power_draw"])
            });
            let power_limit =
                power.and_then(|p| first_power_field(p, &["current_power_limit", "power_limit"]));

            let memory = gpu.children().find(|c| c.has_tag_name("fb_memory_usage"));
            let mem_used = memory.and_then(|m| child_text(m, "used"));
            let mem_total = memory.and_then(|m| child_text(m, "total"));

            let processes = gpu
                .children()
                .find(|c| c.has_tag_name("processes"))
                .map(|p| {
                    p.children()
                        .filter(|c| c.has_tag_name("process_info"))
                        .filter_map(|proc| {
                            let pid = child_text(proc, "pid")?;
                            Some(GpuProcess {
                                pid: pid.parse().ok()?,
                                name: child_text(proc, "process_name").unwrap_or_default(),
                                memory: parse_first_int(child_text(proc, "used_memory").as_deref())
                                    .unwrap_or(0),
                            })
                        })
                        .collect()
                })
                .unwrap_or_default();

            let percent = gpu
                .children()
                .find(|c| c.has_tag_name("utilization"))
                .and_then(|u| child_text(u, "gpu_util"));
            let fan_speed = child_text(gpu, "fan_speed");
            let clock_speed = gpu
                .children()
                .find(|c| c.has_tag_name("clocks"))
                .and_then(|c| child_text(c, "graphics_clock"));

            Some(GpuItem {
                id: format!("nvidia:{index}"),
                vendor: "nvidia".to_string(),
                name,
                utilization: parse_first_int(percent.as_deref()).map(|v| v as f64),
                temperature: parse_first_int(temp.as_deref()),
                power: match (power_draw, power_limit) {
                    (None, None) => None,
                    (draw, limit) => Some(format!(
                        "{} / {}",
                        draw.as_deref().unwrap_or("--"),
                        limit.as_deref().unwrap_or("--")
                    )),
                },
                memory: match (
                    parse_first_int(mem_total.as_deref()),
                    parse_first_int(mem_used.as_deref()),
                ) {
                    (Some(total), Some(used)) => Some(GpuMem {
                        total,
                        used,
                        unit: "MiB".to_string(),
                        processes,
                    }),
                    _ => None,
                },
                fan_speed: parse_first_int(fan_speed.as_deref()),
                clock_speed: parse_first_int(clock_speed.as_deref()),
            })
        })
        .collect()
}

fn amd_entries(raw: &str) -> Vec<Value> {
    let Ok(val) = serde_json::from_str::<Value>(raw.trim()) else {
        return Vec::new();
    };
    match val {
        Value::Array(arr) => arr,
        Value::Object(mut map) => match map.remove("gpu_data") {
            Some(Value::Array(arr)) => arr,
            _ => Vec::new(),
        },
        _ => Vec::new(),
    }
}

fn amd_gpu_key(entry: &Value, fallback: usize) -> usize {
    amd_int(entry.get("gpu"))
        .and_then(|v| usize::try_from(v).ok())
        .unwrap_or(fallback)
}

fn amd_name(entry: &Value) -> Option<String> {
    let direct = ["name", "card_model", "device_name", "product_name"]
        .iter()
        .find_map(|k| entry.get(*k)?.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("N/A"));
    if let Some(n) = direct {
        return Some(n.to_string());
    }
    entry.get("asic").and_then(|asic| {
        ["market_name", "product_name", "name"]
            .iter()
            .find_map(|k| asic.get(*k)?.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("N/A"))
            .map(str::to_string)
    })
}

fn amd_item_from(index: usize, info: Option<&Value>, metric: Option<&Value>) -> GpuItem {
    let pick_in = |v: Option<&Value>, keys: &[&str]| -> Option<Value> {
        let obj = v?;
        keys.iter().find_map(|k| obj.get(*k)).cloned()
    };
    let pick = |keys: &[&str]| pick_in(metric, keys).or_else(|| pick_in(info, keys));

    let name = info
        .and_then(amd_name)
        .or_else(|| metric.and_then(amd_name))
        .unwrap_or_else(|| "Unknown AMD GPU".to_string());

    let temp_raw = pick(&["temperature", "temp", "gpu_temp"]);
    let temp = amd_int(temp_raw.as_ref()).or_else(|| {
        let obj = temp_raw.as_ref()?.as_object()?;
        ["edge", "hotspot", "junction", "current", "mem"]
            .iter()
            .find_map(|k| amd_int(obj.get(*k)))
    });

    let power_obj = pick(&["power"]);
    let power_draw = amd_int(pick(&["power_draw", "current_power"]).as_ref()).or_else(|| {
        let obj = power_obj.as_ref()?.as_object()?;
        ["average_socket_power", "current_socket_power", "socket_power", "power_draw"]
            .iter()
            .find_map(|k| amd_int(obj.get(*k)))
    });
    let power_cap = amd_int(pick(&["power_cap", "power_limit", "max_power"]).as_ref()).or_else(|| {
        let obj = power_obj.as_ref()?.as_object()?;
        ["power_limit", "cap", "max_power"]
            .iter()
            .find_map(|k| amd_int(obj.get(*k)))
    });
    let power = match (power_draw, power_cap) {
        (None, None) => None,
        (Some(d), None) => Some(format!("{d}W")),
        (None, Some(c)) => Some(format!("N/A / {c}W")),
        (Some(d), Some(c)) => Some(format!("{d}W / {c}W")),
    };

    let mem_flat = pick(&["memory", "vram"]);
    let mem_usage = pick(&["mem_usage"]);
    let memory = if let Some(mem) = mem_flat.as_ref()
        && let (Some(total), Some(used)) = (
            amd_int(mem.get("total").or_else(|| mem.get("total_memory"))),
            amd_int(mem.get("used").or_else(|| mem.get("used_memory"))),
        )
    {
        Some(GpuMem {
            total,
            used,
            unit: mem
                .get("unit")
                .and_then(|v| v.as_str())
                .unwrap_or("MB")
                .to_string(),
            processes: mem
                .get("processes")
                .and_then(|v| v.as_array())
                .map(|list| {
                    list.iter()
                        .filter_map(|proc| {
                            let pid = amd_int(proc.get("pid"))?;
                            let memory = amd_int(
                                proc.get("memory").or_else(|| proc.get("used_memory")),
                            )?;
                            Some(GpuProcess {
                                pid,
                                name: proc
                                    .get("name")
                                    .or_else(|| proc.get("process_name"))
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("Unknown")
                                    .to_string(),
                                memory,
                            })
                        })
                        .collect()
                })
                .unwrap_or_default(),
        })
    } else if let Some(mem) = mem_usage.as_ref()
        && let (Some(total), Some(used)) = (
            amd_int(mem.get("total_vram")),
            amd_int(mem.get("used_vram")),
        )
    {
        let unit = mem
            .get("total_vram")
            .and_then(|v| v.get("unit"))
            .and_then(|v| v.as_str())
            .or_else(|| mem.get("used_vram").and_then(|v| v.get("unit")).and_then(|v| v.as_str()))
            .unwrap_or("MB")
            .to_string();
        Some(GpuMem {
            total,
            used,
            unit,
            processes: Vec::new(),
        })
    } else {
        None
    };

    let utilization = amd_int(pick(&["utilization", "gpu_util", "activity"]).as_ref())
        .or_else(|| {
            let usage = pick(&["usage"])?;
            amd_int(usage.get("gfx_activity"))
        })
        .map(|v| v as f64);

    let fan_speed = amd_int(pick(&["fan_speed", "fan_rpm"]).as_ref()).or_else(|| {
        let fan = pick(&["fan"])?;
        amd_int(fan.get("rpm"))
    });

    let clock_speed = amd_int(pick(&["clock_speed", "gpu_clock", "sclk"]).as_ref()).or_else(|| {
        let clock = pick(&["clock"])?;
        ["gfx_0", "gfx", "sclk"]
            .iter()
            .find_map(|k| clock.get(*k).and_then(|c| amd_int(c.get("clk").or(Some(c)))))
    });

    GpuItem {
        id: format!("amd:{index}"),
        vendor: "amd".to_string(),
        name,
        utilization,
        temperature: temp,
        power,
        memory,
        fan_speed,
        clock_speed,
    }
}

/// Parses `amd-smi` (`static --asic --json` + `metric --json`) and `rocm-smi` JSON output.
pub fn parse_amd_json(raw: &str) -> Vec<GpuItem> {
    let has_markers = raw.contains("__SBM_AMD_STATIC_BEGIN__")
        || raw.contains("__SBM_AMD_LIST_BEGIN__")
        || raw.contains("__SBM_AMD_METRIC_BEGIN__");
    if has_markers {
        let info_body = raw
            .split_once("__SBM_AMD_STATIC_BEGIN__")
            .map(|(_, r)| r.split("__SBM_AMD_STATIC_END__").next().unwrap_or(""))
            .or_else(|| {
                raw.split_once("__SBM_AMD_LIST_BEGIN__")
                    .map(|(_, r)| r.split("__SBM_AMD_LIST_END__").next().unwrap_or(""))
            })
            .unwrap_or("");
        let metric_body = raw
            .split_once("__SBM_AMD_METRIC_BEGIN__")
            .map(|(_, r)| r.split("__SBM_AMD_METRIC_END__").next().unwrap_or(""))
            .unwrap_or("");
        let info_entries = amd_entries(info_body);
        let metric_entries = amd_entries(metric_body);

        let mut info_by_id: HashMap<usize, Value> = HashMap::new();
        let mut order: Vec<usize> = Vec::new();
        for (i, entry) in info_entries.into_iter().enumerate() {
            let k = amd_gpu_key(&entry, i);
            if !info_by_id.contains_key(&k) {
                order.push(k);
            }
            info_by_id.insert(k, entry);
        }
        let mut metric_by_id: HashMap<usize, Value> = HashMap::new();
        for (i, entry) in metric_entries.into_iter().enumerate() {
            let k = amd_gpu_key(&entry, i);
            if !info_by_id.contains_key(&k) && !metric_by_id.contains_key(&k) {
                order.push(k);
            }
            metric_by_id.insert(k, entry);
        }
        return order
            .into_iter()
            .map(|k| amd_item_from(k, info_by_id.get(&k), metric_by_id.get(&k)))
            .collect();
    }

    amd_entries(raw)
        .iter()
        .enumerate()
        .map(|(index, gpu)| amd_item_from(amd_gpu_key(gpu, index), Some(gpu), Some(gpu)))
        .collect()
}

fn finite_f64_to_i64(f: f64) -> Option<i64> {
    if !f.is_finite() {
        return None;
    }
    let rounded = f.round();
    if rounded >= i64::MIN as f64 && rounded < 9_223_372_036_854_775_808.0 {
        Some(rounded as i64)
    } else {
        None
    }
}

fn amd_int(value: Option<&Value>) -> Option<i64> {
    match value {
        Some(Value::Object(map)) => amd_int(map.get("value")),
        Some(Value::Number(n)) => n.as_i64().or_else(|| n.as_f64().and_then(finite_f64_to_i64)),
        Some(Value::String(s)) => {
            let trimmed = s.trim();
            let bytes = trimmed.as_bytes();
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
                return None;
            }
            let mut end = i;
            if end < bytes.len() && matches!(bytes[end], b'e' | b'E') {
                let mut exp = end + 1;
                if exp < bytes.len() && matches!(bytes[exp], b'+' | b'-') {
                    exp += 1;
                }
                let exp_start = exp;
                while exp < bytes.len() && bytes[exp].is_ascii_digit() {
                    exp += 1;
                }
                if exp > exp_start {
                    end = exp;
                }
            }
            let num = &trimmed[..end];
            num.parse::<i64>()
                .ok()
                .or_else(|| num.parse::<f64>().ok().and_then(finite_f64_to_i64))
        }
        _ => None,
    }
}

/// Parses Linux DRM sysfs (AMD) and `intel_gpu_top` (Intel) marker-delimited blocks.
pub fn parse_linux_drm(raw: &str) -> Vec<GpuItem> {
    raw.split("__SBM_GPU_BEGIN__")
        .skip(1)
        .filter_map(|block| block.split("__SBM_GPU_END__").next())
        .filter_map(parse_drm_block)
        .collect()
}

/// Parses combined output emitted by `LIVE_GPU_CMD` or `WINDOWS_LIVE_GPU_CMD`.
pub fn parse_combined_live(raw: &str) -> Vec<GpuItem> {
    let mut gpus = Vec::new();
    if let Some((_, rest)) = raw.split_once("__SBM_NV_BEGIN__") {
        let nv_body = rest.split("__SBM_NV_END__").next().unwrap_or("");
        gpus.extend(parse_nvidia_xml(nv_body));
    }
    if let Some((_, rest)) = raw.split_once("__SBM_AMD_BEGIN__") {
        let amd_body = rest.split("__SBM_AMD_END__").next().unwrap_or("");
        gpus.extend(parse_amd_json(amd_body));
    }
    gpus.extend(parse_linux_drm(raw));
    gpus
}

fn parse_drm_block(block: &str) -> Option<GpuItem> {
    let mut fields = HashMap::new();
    let mut payload = Vec::new();
    let mut in_payload = false;
    for line in block.lines().map(str::trim).filter(|l| !l.is_empty()) {
        if !in_payload {
            if line.starts_with('[') || line.starts_with('{') {
                in_payload = true;
            } else if let Some((k, v)) = line.split_once('=') {
                fields.insert(k, v);
                continue;
            }
        }
        if in_payload {
            payload.push(line);
        }
    }

    let vendor = fields.get("vendor")?.to_string();
    let id = fields.get("id").copied().unwrap_or("unknown").to_string();
    let name = fields
        .get("name")
        .copied()
        .filter(|n| !n.is_empty())
        .unwrap_or("Unknown GPU")
        .to_string();

    match vendor.as_str() {
        "amd" => Some(GpuItem {
            id,
            vendor,
            name,
            utilization: fields
                .get("usage")
                .and_then(|v| v.parse::<f64>().ok())
                .filter(|v| v.is_finite()),
            temperature: fields
                .get("temperature_millidegrees")
                .and_then(|v| v.parse::<i64>().ok())
                .map(|v| v / 1000),
            power: fields
                .get("power_microwatts")
                .and_then(|v| v.parse::<f64>().ok())
                .filter(|v| v.is_finite() && *v >= 0.0)
                .map(|v| format!("{:.2} W", v / 1_000_000.0)),
            memory: drm_memory(&fields),
            fan_speed: fields.get("fan_rpm").and_then(|v| v.parse().ok()),
            clock_speed: None,
        }),
        "intel" => {
            let sample = last_intel_sample(&payload.join("\n"));
            let utilization = sample
                .as_ref()
                .and_then(|s| s.get("engines"))
                .and_then(Value::as_object)
                .and_then(|engines| {
                    engines
                        .values()
                        .filter_map(|e| e.get("busy").and_then(Value::as_f64))
                        .filter(|v| v.is_finite())
                        .reduce(f64::max)
                });
            let power = sample
                .as_ref()
                .and_then(|s| s.get("power"))
                .and_then(|v| v.get("GPU"))
                .and_then(Value::as_f64)
                .map(|v| format!("{v:.2} W"));
            let clock_speed = sample
                .as_ref()
                .and_then(|s| s.get("frequency"))
                .and_then(|v| v.get("actual"))
                .and_then(Value::as_f64)
                .map(|v| v.round() as i64);
            Some(GpuItem {
                id,
                vendor,
                name,
                utilization,
                temperature: None,
                power,
                memory: None,
                fan_speed: None,
                clock_speed,
            })
        }
        _ => None,
    }
}

fn drm_memory(fields: &HashMap<&str, &str>) -> Option<GpuMem> {
    let used = fields.get("memory_used_bytes").and_then(|v| v.parse::<i64>().ok())?;
    let total = fields.get("memory_total_bytes").and_then(|v| v.parse::<i64>().ok())?;
    Some(GpuMem {
        used: used / 1_048_576,
        total: total / 1_048_576,
        unit: "MiB".to_string(),
        processes: Vec::new(),
    })
}

fn last_intel_sample(raw: &str) -> Option<Value> {
    if let Ok(value) = serde_json::from_str::<Value>(raw) {
        return match value {
            Value::Array(values) => values.into_iter().rev().find(Value::is_object),
            Value::Object(_) => Some(value),
            _ => None,
        };
    }
    json_objects(raw)
        .into_iter()
        .filter_map(|obj| serde_json::from_str::<Value>(obj).ok())
        .next_back()
}

fn json_objects(raw: &str) -> Vec<&str> {
    let mut result = Vec::new();
    let mut start = None;
    let mut depth = 0usize;
    let mut in_string = false;
    let mut escaped = false;
    for (index, ch) in raw.char_indices() {
        if in_string {
            if escaped {
                escaped = false;
            } else if ch == '\\' {
                escaped = true;
            } else if ch == '"' {
                in_string = false;
            }
            continue;
        }
        if ch == '"' {
            in_string = true;
            continue;
        }
        match ch {
            '{' => {
                if depth == 0 {
                    start = Some(index);
                }
                depth += 1;
            }
            '}' if depth > 0 => {
                depth -= 1;
                if depth == 0
                    && let Some(s) = start.take()
                {
                    result.push(&raw[s..=index]);
                }
            }
            _ => {}
        }
    }
    result
}

/// Extracts live power draw in watts from strings like `24.55 W / 350.00 W`.
pub fn power_draw_watts(power: &str) -> Option<f64> {
    let draw = power.rsplit_once(" / ").map_or(power, |(d, _)| d).trim();
    let number: String = draw
        .chars()
        .take_while(|c| c.is_ascii_digit() || *c == '.')
        .collect();
    number.parse::<f64>().ok().filter(|w| w.is_finite() && *w >= 0.0)
}

pub fn summarize(gpus: &[GpuItem]) -> (usize, Option<f64>, Option<f64>, Option<f64>) {
    let count = gpus.len();
    let mut max_util: Option<f64> = None;
    let mut max_temp: Option<f64> = None;
    let mut max_vram_pct: Option<f64> = None;
    for g in gpus {
        if let Some(u) = g.utilization.filter(|v| v.is_finite()) {
            max_util = Some(max_util.map_or(u, |m| m.max(u)));
        }
        if let Some(t) = g.temperature {
            let tf = t as f64;
            max_temp = Some(max_temp.map_or(tf, |m| m.max(tf)));
        }
        if let Some(mem) = &g.memory
            && mem.total > 0
        {
            let pct = (mem.used as f64 / mem.total as f64 * 100.0).clamp(0.0, 100.0);
            max_vram_pct = Some(max_vram_pct.map_or(pct, |m| m.max(pct)));
        }
    }
    (count, max_util, max_temp, max_vram_pct)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_nvidia_575_xml_and_power() {
        let xml = r#"<!DOCTYPE nvidia_smi_log SYSTEM "nvsmi_device_v12.dtd">
<nvidia_smi_log>
  <gpu id="00000000:01:00.0">
    <product_name>NVIDIA GeForce RTX 4090</product_name>
    <fan_speed>35 %</fan_speed>
    <fb_memory_usage>
      <total>24564 MiB</total>
      <used>8192 MiB</used>
    </fb_memory_usage>
    <utilization>
      <gpu_util>68 %</gpu_util>
    </utilization>
    <temperature>
      <gpu_temp>64 C</gpu_temp>
    </temperature>
    <gpu_power_readings>
      <average_power_draw>210.50 W</average_power_draw>
      <current_power_limit>450.00 W</current_power_limit>
    </gpu_power_readings>
    <processes>
      <process_info>
        <pid>1234</pid>
        <process_name>/usr/bin/python3</process_name>
        <used_memory>7500 MiB</used_memory>
      </process_info>
    </processes>
  </gpu>
</nvidia_smi_log>"#;
        let gpus = parse_nvidia_xml(xml);
        assert_eq!(gpus.len(), 1);
        assert_eq!(gpus[0].vendor, "nvidia");
        assert_eq!(gpus[0].utilization, Some(68.0));
        assert_eq!(gpus[0].temperature, Some(64));
        assert_eq!(gpus[0].fan_speed, Some(35));
        assert_eq!(gpus[0].power.as_deref(), Some("210.50 W / 450.00 W"));
        assert_eq!(power_draw_watts(gpus[0].power.as_deref().unwrap()), Some(210.5));
        let mem = gpus[0].memory.as_ref().unwrap();
        assert_eq!((mem.used, mem.total), (8192, 24564));
        assert_eq!(mem.processes.len(), 1);
        assert_eq!(mem.processes[0].pid, 1234);
    }

    #[test]
    fn parses_linux_drm_amd_and_intel() {
        let raw = "\
__SBM_GPU_BEGIN__
vendor=amd
id=0000:04:00.0
name=AMD Radeon 780M
usage=42
temperature_millidegrees=51000
power_microwatts=18500000
fan_rpm=1200
memory_used_bytes=1073741824
memory_total_bytes=4294967296
__SBM_GPU_END__
__SBM_GPU_BEGIN__
vendor=intel
id=0000:00:02.0
name=Intel UHD Graphics
source=intel_gpu_top
[{\"engines\":{\"Render/3D\":{\"busy\":12.5}},\"power\":{\"GPU\":4.2},\"frequency\":{\"actual\":850.0}}
__SBM_GPU_END__";
        let gpus = parse_linux_drm(raw);
        assert_eq!(gpus.len(), 2);
        assert_eq!(gpus[0].vendor, "amd");
        assert_eq!(gpus[0].utilization, Some(42.0));
        assert_eq!(gpus[0].temperature, Some(51));
        assert_eq!(gpus[0].memory.as_ref().unwrap().used, 1024);
        assert_eq!(gpus[1].vendor, "intel");
        assert_eq!(gpus[1].utilization, Some(12.5));
        assert_eq!(gpus[1].clock_speed, Some(850));
    }

    #[test]
    fn parses_amd_smi_json() {
        let raw = r#"[{"name":"RX 7900 XTX","temperature":"55 C","utilization":"70%","power_draw":240,"power_cap":355,"memory":{"total":24576,"used":6144,"unit":"MB"}}]"#;
        let gpus = parse_amd_json(raw);
        assert_eq!(gpus.len(), 1);
        assert_eq!(gpus[0].name, "RX 7900 XTX");
        assert_eq!(gpus[0].temperature, Some(55));
        assert_eq!(gpus[0].utilization, Some(70.0));
        assert_eq!(gpus[0].power.as_deref(), Some("240W / 355W"));
    }

    #[test]
    fn filters_non_finite_drm_values() {
        let raw = "__SBM_GPU_BEGIN__\nvendor=amd\nid=0\nname=AMD\nusage=NaN\npower_microwatts=inf\n__SBM_GPU_END__";
        let gpus = parse_linux_drm(raw);
        assert_eq!(gpus.len(), 1);
        assert_eq!(gpus[0].utilization, None);
        assert_eq!(gpus[0].power, None);
    }

    #[test]
    fn amd_int_parses_leading_signed_number_and_nvidia_allows_missing_temp() {
        let raw = r#"[{"name":"RX 7900","temperature":"-5 C","power_draw":"210.50 W","power_cap":"355.20 W","utilization":"42.4%"}]"#;
        let amd = parse_amd_json(raw);
        assert_eq!(amd[0].temperature, Some(-5));
        assert_eq!(amd[0].power.as_deref(), Some("211W / 355W"));
        assert_eq!(amd[0].utilization, Some(42.0));
        assert_eq!(amd_int(Some(&serde_json::json!(1e30))), None);
        assert_eq!(amd_int(Some(&serde_json::json!("-1e30"))), None);

        let xml = r#"<nvidia_smi_log><gpu><product_name>Tesla T4</product_name><utilization><gpu_util>15 %</gpu_util></utilization></gpu></nvidia_smi_log>"#;
        let nv = parse_nvidia_xml(xml);
        assert_eq!(nv.len(), 1);
        assert_eq!(nv[0].name, "Tesla T4");
        assert_eq!(nv[0].temperature, None);
        assert_eq!(nv[0].utilization, Some(15.0));
    }

    #[test]
    fn parses_amd_smi_static_and_metric_sections_and_power_cap_only() {
        let combined = r#"
__SBM_AMD_STATIC_BEGIN__
[{"gpu": 0, "asic": {"market_name": "AMD Radeon RX 7900 XTX"}}]
__SBM_AMD_STATIC_END__
__SBM_AMD_METRIC_BEGIN__
{
  "gpu_data": [{
    "gpu": 0,
    "usage": {"gfx_activity": {"value": 73, "unit": "%"}},
    "temperature": {"edge": {"value": 58, "unit": "C"}},
    "power": {
      "average_socket_power": {"value": "N/A", "unit": "W"},
      "current_socket_power": {"value": 245, "unit": "W"},
      "power_limit": {"value": 355, "unit": "W"}
    },
    "mem_usage": {
      "total_vram": {"value": 24576, "unit": "MB"},
      "used_vram": {"value": 6144, "unit": "MB"}
    },
    "fan": {"rpm": {"value": 1450, "unit": "RPM"}},
    "clock": {"gfx_0": {"clk": {"value": 2480, "unit": "MHz"}}}
  }]
}
__SBM_AMD_METRIC_END__
"#;
        let gpus = parse_amd_json(combined);
        assert_eq!(gpus.len(), 1);
        assert_eq!(gpus[0].id, "amd:0");
        assert_eq!(gpus[0].name, "AMD Radeon RX 7900 XTX");
        assert_eq!(gpus[0].utilization, Some(73.0));
        assert_eq!(gpus[0].temperature, Some(58));
        assert_eq!(gpus[0].power.as_deref(), Some("245W / 355W"));
        assert_eq!(gpus[0].fan_speed, Some(1450));
        assert_eq!(gpus[0].clock_speed, Some(2480));
        let mem = gpus[0].memory.as_ref().unwrap();
        assert_eq!((mem.used, mem.total, mem.unit.as_str()), (6144, 24576, "MB"));

        // Fan percentage must NOT be misreported as RPM when rpm is N/A.
        let fan_pct = parse_amd_json(r#"[{"name":"RX 7900","fan":{"rpm":{"value":"N/A"},"usage":{"value":45,"unit":"%"}}}]"#);
        assert_eq!(fan_pct[0].fan_speed, None);

        // Missing power_draw with present power_cap must not format as "N/AW / 355W".
        let cap_only = parse_amd_json(r#"[{"name":"RX 7900","power_cap":355}]"#);
        assert_eq!(cap_only[0].power.as_deref(), Some("N/A / 355W"));

        // Linux DRM commands fall back from power1_average to power1_input (RDNA 3)
        // and LIVE_GPU_CMD reuses LINUX_DRM_CMD verbatim.
        assert!(LINUX_DRM_CMD.contains("power1_average"));
        assert!(LINUX_DRM_CMD.contains("power1_input"));
        assert!(LIVE_GPU_CMD.contains(LINUX_DRM_CMD));
        assert!(WINDOWS_AMD_CMD.contains("amd-smi static --asic --json"));
        assert!(WINDOWS_AMD_CMD.contains("amd-smi metric --json"));
        assert!(WINDOWS_AMD_CMD.contains("Get-Variable LASTEXITCODE -ValueOnly"));
        assert!(WINDOWS_AMD_CMD.contains("if ((Get-Variable ok -ValueOnly) -eq 0) { exit 1 } else { exit 0 }"));
        assert!(!WINDOWS_AMD_CMD.contains('$'));
        assert!(WINDOWS_LIVE_GPU_CMD.contains("amd-smi static --asic --json"));
        assert!(WINDOWS_LIVE_GPU_CMD.contains("amd-smi metric --json"));
        assert!(!WINDOWS_LIVE_GPU_CMD.contains("exit 1"));
        assert!(!WINDOWS_LIVE_GPU_CMD.contains('$'));
    }
}
