//! Host-mediated server-side CLI dependency detection, package mapping, and
//! safe install planning shared by ServerBox App (`sbm_ffi`) and ServerBox Monitor.
//!
//! Plugins declare required/optional CLI tools in `manifest.json` (`dependencies`)
//! without needing `root` permission; the host probes tool availability and OS/distro
//! metadata with a single non-root command, resolves validated package names, shows
//! the exact command for user confirmation, and executes installation under host-owned
//! privilege escalation.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use sbm_plugin_sdk::i18n::{Lang, pick_zh_tw};
use serde::{Deserialize, Serialize};

use crate::package::{localized_text, valid_localized};

pub const MAX_DEPENDENCIES: usize = 32;
pub const MAX_TOOL_NAME_BYTES: usize = 64;
pub const MAX_GROUP_NAME_BYTES: usize = 32;
pub const MAX_PACKAGE_NAME_BYTES: usize = 128;
pub const MAX_PACKAGES_PER_PM: usize = 8;

/// Package managers recognized in `manifest.dependencies[].packages` and host probes.
pub const KNOWN_PACKAGE_MANAGERS: &[&str] = &[
    "apt", "dnf", "yum", "apk", "pacman", "zypper", "brew", "pkg",
];

fn is_false(b: &bool) -> bool {
    !*b
}

/// One server-side CLI dependency declared in a plugin's `manifest.json`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ManifestDependency {
    /// Canonical executable name probed via `command -v` (e.g. `smartctl`, `lsblk`, `mkfs.ext4`).
    pub tool: String,
    /// True when the plugin's primary features cannot run without this tool (or its `group`).
    #[serde(default)]
    pub required: bool,
    /// Optional any-of group identifier (e.g. `"firewall"` for `ufw` | `firewalld`).
    /// Satisfied as soon as any member in the group is installed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group: Option<String>,
    /// Target OS families where this dependency applies (`linux`, `macos`, `darwin`, `freebsd`, `windows`).
    /// Empty means all OS families.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub os: Vec<String>,
    /// Optional short localized explanation (plain string or locale map like `manifest.title`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub purpose: Option<serde_json::Value>,
    /// Optional per-package-manager overrides for tools outside the built-in registry.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub packages: BTreeMap<String, Vec<String>>,
    /// Forces manual-only copy guidance instead of automated package-manager execution.
    #[serde(default, skip_serializing_if = "is_false")]
    pub manual_only: bool,
}

impl ManifestDependency {
    /// Whether this dependency applies to a normalized host OS family (`linux`, `macos`, `freebsd`, `windows`, `other`).
    pub fn applies_to_os(&self, host_os: &str) -> bool {
        if self.os.is_empty() {
            return true;
        }
        let norm = normalize_os_label(host_os);
        self.os.iter().any(|o| normalize_os_label(o) == norm)
    }

    pub fn purpose_for(&self, locale: &str) -> Option<String> {
        self.purpose.as_ref().and_then(|v| localized_text(v, locale))
    }
}

/// Validates a CLI tool name used in `manifest.dependencies` and `OpenDeps` actions/effects.
pub fn validate_tool_name(tool: &str) -> Result<(), String> {
    if tool.is_empty() || tool.len() > MAX_TOOL_NAME_BYTES {
        return Err("invalid dependency tool length".into());
    }
    let bytes = tool.as_bytes();
    if !bytes[0].is_ascii_alphanumeric() {
        return Err(format!("dependency tool `{tool}` must start with an ASCII letter or digit"));
    }
    if tool.contains("..") {
        return Err(format!("dependency tool `{tool}` must not contain `..`"));
    }
    if !bytes
        .iter()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-' | b'+'))
    {
        return Err(format!("dependency tool `{tool}` contains forbidden characters"));
    }
    Ok(())
}

/// Validates a distro package name against strict non-flag, shell-safe ASCII characters.
///
/// Specifically blocks `apt-get(8)` uninstall modifiers (trailing `-`),
/// obvious regex quantifiers (`.+`, trailing `.`), and flag injection (`-x`).
/// Note: APT also treats dotted names like `l.b` as regexes when no exact
/// package exists; exact-match enforcement for dotted APT package names is
/// handled in the APT command generators via `apt-cache pkgnames`.
pub fn validate_package_name(pkg: &str) -> Result<(), String> {
    if pkg.is_empty() || pkg.len() > MAX_PACKAGE_NAME_BYTES {
        return Err("invalid package name length".into());
    }
    let bytes = pkg.as_bytes();
    if !bytes[0].is_ascii_alphanumeric() {
        return Err(format!("package name `{pkg}` must start with an ASCII letter or digit"));
    }
    // Trailing `-` instructs `apt-get install` to REMOVE the package, and
    // trailing `.` / `_` are never valid distro package names (only `+`, e.g. `g++`).
    let last = *bytes.last().unwrap();
    if !(last.is_ascii_alphanumeric() || last == b'+') {
        return Err(format!(
            "package name `{pkg}` must end with an ASCII letter, digit, or `+`"
        ));
    }
    if pkg.contains("..") {
        return Err(format!("package name `{pkg}` must not contain `..`"));
    }
    for (i, &b) in bytes.iter().enumerate() {
        if !(b.is_ascii_alphanumeric() || matches!(b, b'.' | b'+' | b'_' | b'-')) {
            return Err(format!("package name `{pkg}` contains forbidden characters"));
        }
        // Dots are only allowed between two ASCII alphanumerics (e.g. `python3.12`),
        // rejecting malformed forms such as `a.+` or `a.+-` (exact APT package
        // existence for dotted names is verified at install time via `apt-cache pkgnames`).
        if b == b'.'
            && (i == 0
                || i + 1 >= bytes.len()
                || !bytes[i - 1].is_ascii_alphanumeric()
                || !bytes[i + 1].is_ascii_alphanumeric())
        {
            return Err(format!(
                "package name `{pkg}` contains invalid dot placement"
            ));
        }
    }
    Ok(())
}

fn validate_group_name(group: &str) -> Result<(), String> {
    if group.is_empty() || group.len() > MAX_GROUP_NAME_BYTES {
        return Err("invalid dependency group length".into());
    }
    if !group
        .bytes()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'-'))
    {
        return Err(format!("invalid dependency group `{group}`"));
    }
    Ok(())
}

/// Validates the optional `dependencies` array declared in `manifest.json`.
pub fn validate_dependencies(deps: &[ManifestDependency]) -> Result<(), String> {
    if deps.len() > MAX_DEPENDENCIES {
        return Err(format!("too many dependencies (max {MAX_DEPENDENCIES})"));
    }
    let mut seen = BTreeSet::new();
    for dep in deps {
        validate_tool_name(&dep.tool)?;
        if !seen.insert(dep.tool.as_str()) {
            return Err(format!("duplicate dependency tool `{}`", dep.tool));
        }
        if let Some(group) = dep.group.as_deref() {
            validate_group_name(group)?;
        }
        if dep.os.len() > 16
            || !dep.os.iter().all(|o| {
                (1..=32).contains(&o.len())
                    && o.bytes()
                        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b"._-".contains(&b))
            })
        {
            return Err(format!("invalid os list for dependency `{}`", dep.tool));
        }
        if dep.purpose.as_ref().is_some_and(|p| !valid_localized(p, 160)) {
            return Err(format!("invalid purpose for dependency `{}`", dep.tool));
        }
        for (pm, pkgs) in &dep.packages {
            if !KNOWN_PACKAGE_MANAGERS.contains(&pm.as_str()) {
                return Err(format!(
                    "unknown package manager `{pm}` in dependency `{}`",
                    dep.tool
                ));
            }
            if pkgs.is_empty() || pkgs.len() > MAX_PACKAGES_PER_PM {
                return Err(format!(
                    "invalid package list length for `{pm}` in dependency `{}`",
                    dep.tool
                ));
            }
            for pkg in pkgs {
                validate_package_name(pkg)?;
            }
        }
    }
    Ok(())
}

/// Supported host package managers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PackageManager {
    Apt,
    Dnf,
    Yum,
    Apk,
    Pacman,
    Zypper,
    Brew,
    Pkg,
}

impl PackageManager {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Apt => "apt",
            Self::Dnf => "dnf",
            Self::Yum => "yum",
            Self::Apk => "apk",
            Self::Pacman => "pacman",
            Self::Zypper => "zypper",
            Self::Brew => "brew",
            Self::Pkg => "pkg",
        }
    }

    pub fn from_str_opt(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "apt" | "apt-get" => Some(Self::Apt),
            "dnf" => Some(Self::Dnf),
            "yum" => Some(Self::Yum),
            "apk" => Some(Self::Apk),
            "pacman" => Some(Self::Pacman),
            "zypper" => Some(Self::Zypper),
            "brew" => Some(Self::Brew),
            "pkg" => Some(Self::Pkg),
            _ => None,
        }
    }

    /// Whether automated non-interactive root installation is supported in-app / in-Monitor.
    /// Homebrew forbids root execution and BSD/macOS platforms use manual copy guidance.
    pub const fn supports_auto_install(self) -> bool {
        matches!(
            self,
            Self::Apt | Self::Dnf | Self::Yum | Self::Apk | Self::Pacman | Self::Zypper
        )
    }
}

/// Probed target host OS, distribution, and package manager summary.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostEnv {
    /// Normalized OS family: `linux`, `macos`, `freebsd`, `windows`, `other`.
    pub os: String,
    /// Raw `uname -s` value (or OS name).
    pub os_raw: String,
    /// Lowercased `/etc/os-release` `ID`, if present.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub distro_id: Option<String>,
    /// Human-readable OS / distribution name (e.g. `Debian GNU/Linux 12 (bookworm)`).
    pub distro_name: String,
    /// Detected primary package manager, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub package_manager: Option<PackageManager>,
    /// True when the probed account has `uid == 0`.
    pub is_root: bool,
    /// True when the detected package manager supports automated non-interactive install.
    pub can_auto_install: bool,
}

/// Availability state of a single declared dependency on the target host.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum DepStatus {
    Installed,
    Missing,
    Outdated { reason: String },
}

/// Probed status and resolved package guidance for one declared dependency.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DepItemReport {
    pub tool: String,
    pub required: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group: Option<String>,
    /// True when `group` is set and at least one member in the group is installed.
    pub group_satisfied: bool,
    /// True when this tool is the distro-preferred choice within its group.
    pub recommended: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub purpose: Option<String>,
    pub status: DepStatus,
    /// Resolved package name(s) for the detected package manager (empty if unknown).
    #[serde(default)]
    pub packages: Vec<String>,
    /// True when this item cannot be auto-installed (e.g. ZFS kernel module, macOS `brew`,
    /// FreeBSD `pkg`, unknown package manager, or `Outdated`).
    pub manual_only: bool,
    /// Copyable command for this individual dependency (install or upgrade when outdated).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub manual_command: Option<String>,
    /// Optional localized explanation (e.g. manual-only, outdated, or BusyBox replacement guidance).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

/// Complete dependency check report for a plugin against a target server.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DepCheckReport {
    pub host: HostEnv,
    pub items: Vec<DepItemReport>,
    /// Unsatisfied required dependencies (each unsatisfied `group` counted once).
    pub missing_required_count: u32,
    /// Required dependencies present on disk but too old for plugin flags.
    pub outdated_required_count: u32,
    /// Auto-installable missing optional dependencies (excludes manual-only items like `zpool`).
    pub missing_optional_count: u32,
}

/// Confirmed installation plan generated exclusively from validated manifest packages.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DepInstallPlan {
    pub packages: Vec<String>,
    /// Exact command shown in the confirmation sheet (with `sudo ` prefix when non-root).
    pub display_command: String,
    /// Non-interactive root execution script (without `sudo`), or `None` when manual-only.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub root_script: Option<String>,
    pub can_auto_install: bool,
}

/// Built-in metadata for well-known server CLI tools.
struct BuiltinTool {
    tool: &'static str,
    manual_only: bool,
    apt: &'static [&'static str],
    dnf: &'static [&'static str],
    yum: &'static [&'static str],
    apk: &'static [&'static str],
    pacman: &'static [&'static str],
    zypper: &'static [&'static str],
    brew: &'static [&'static str],
    pkg: &'static [&'static str],
}

impl BuiltinTool {
    fn packages_for(&self, pm: PackageManager) -> &'static [&'static str] {
        match pm {
            PackageManager::Apt => self.apt,
            PackageManager::Dnf => self.dnf,
            PackageManager::Yum => self.yum,
            PackageManager::Apk => self.apk,
            PackageManager::Pacman => self.pacman,
            PackageManager::Zypper => self.zypper,
            PackageManager::Brew => self.brew,
            PackageManager::Pkg => self.pkg,
        }
    }
}

const BUILTIN_TOOLS: &[BuiltinTool] = &[
    BuiltinTool {
        tool: "lsblk",
        manual_only: false,
        apt: &["util-linux"],
        dnf: &["util-linux"],
        yum: &["util-linux"],
        apk: &["util-linux"],
        pacman: &["util-linux"],
        zypper: &["util-linux"],
        brew: &[],
        pkg: &[],
    },
    BuiltinTool {
        tool: "sfdisk",
        manual_only: false,
        // Debian/Ubuntu split sfdisk out of util-linux into `fdisk`.
        apt: &["fdisk"],
        dnf: &["util-linux"],
        yum: &["util-linux"],
        apk: &["util-linux"],
        pacman: &["util-linux"],
        zypper: &["util-linux"],
        brew: &[],
        pkg: &[],
    },
    BuiltinTool {
        tool: "wipefs",
        manual_only: false,
        apt: &["util-linux"],
        dnf: &["util-linux"],
        yum: &["util-linux"],
        apk: &["util-linux"],
        pacman: &["util-linux"],
        zypper: &["util-linux"],
        brew: &[],
        pkg: &[],
    },
    BuiltinTool {
        tool: "smartctl",
        manual_only: false,
        apt: &["smartmontools"],
        dnf: &["smartmontools"],
        yum: &["smartmontools"],
        apk: &["smartmontools"],
        pacman: &["smartmontools"],
        zypper: &["smartmontools"],
        brew: &["smartmontools"],
        pkg: &["smartmontools"],
    },
    BuiltinTool {
        tool: "mdadm",
        manual_only: false,
        apt: &["mdadm"],
        dnf: &["mdadm"],
        yum: &["mdadm"],
        apk: &["mdadm"],
        pacman: &["mdadm"],
        zypper: &["mdadm"],
        brew: &[],
        pkg: &[],
    },
    BuiltinTool {
        tool: "cryptsetup",
        manual_only: false,
        apt: &["cryptsetup"],
        dnf: &["cryptsetup"],
        yum: &["cryptsetup"],
        apk: &["cryptsetup"],
        pacman: &["cryptsetup"],
        zypper: &["cryptsetup"],
        brew: &[],
        pkg: &[],
    },
    BuiltinTool {
        tool: "mkfs.ext4",
        manual_only: false,
        apt: &["e2fsprogs"],
        dnf: &["e2fsprogs"],
        yum: &["e2fsprogs"],
        apk: &["e2fsprogs"],
        pacman: &["e2fsprogs"],
        zypper: &["e2fsprogs"],
        brew: &[],
        pkg: &[],
    },
    BuiltinTool {
        tool: "mkfs.xfs",
        manual_only: false,
        apt: &["xfsprogs"],
        dnf: &["xfsprogs"],
        yum: &["xfsprogs"],
        apk: &["xfsprogs"],
        pacman: &["xfsprogs"],
        zypper: &["xfsprogs"],
        brew: &[],
        pkg: &[],
    },
    BuiltinTool {
        tool: "mkfs.btrfs",
        manual_only: false,
        apt: &["btrfs-progs"],
        dnf: &["btrfs-progs"],
        yum: &["btrfs-progs"],
        apk: &["btrfs-progs"],
        pacman: &["btrfs-progs"],
        zypper: &["btrfsprogs"],
        brew: &[],
        pkg: &[],
    },
    BuiltinTool {
        // OpenZFS requires kernel modules / DKMS / contrib or third-party repos.
        tool: "zpool",
        manual_only: true,
        apt: &["zfsutils-linux"],
        dnf: &["zfs"],
        yum: &["zfs"],
        apk: &["zfs"],
        pacman: &["zfs-utils"],
        zypper: &["zfs"],
        brew: &[],
        pkg: &[],
    },
    BuiltinTool {
        tool: "smbd",
        manual_only: false,
        apt: &["samba"],
        dnf: &["samba"],
        yum: &["samba"],
        apk: &["samba"],
        pacman: &["samba"],
        zypper: &["samba"],
        brew: &[],
        pkg: &["samba420"],
    },
    BuiltinTool {
        tool: "testparm",
        manual_only: false,
        apt: &["samba"],
        dnf: &["samba"],
        yum: &["samba"],
        apk: &["samba"],
        pacman: &["samba"],
        zypper: &["samba"],
        brew: &[],
        pkg: &["samba420"],
    },
    BuiltinTool {
        tool: "exportfs",
        manual_only: false,
        apt: &["nfs-kernel-server"],
        dnf: &["nfs-utils"],
        yum: &["nfs-utils"],
        apk: &["nfs-utils"],
        pacman: &["nfs-utils"],
        zypper: &["nfs-kernel-server"],
        brew: &[],
        pkg: &[],
    },
    BuiltinTool {
        tool: "iperf3",
        manual_only: false,
        apt: &["iperf3"],
        dnf: &["iperf3"],
        yum: &["iperf3"],
        apk: &["iperf3"],
        pacman: &["iperf3"],
        zypper: &["iperf3"],
        brew: &["iperf3"],
        pkg: &["iperf3"],
    },
    BuiltinTool {
        tool: "iperf",
        manual_only: false,
        apt: &["iperf"],
        dnf: &["iperf"],
        yum: &["iperf"],
        apk: &["iperf"],
        pacman: &["iperf"],
        zypper: &["iperf"],
        brew: &["iperf"],
        pkg: &["iperf"],
    },
    BuiltinTool {
        tool: "ufw",
        manual_only: false,
        apt: &["ufw"],
        dnf: &["ufw"],
        yum: &["ufw"],
        apk: &["ufw"],
        pacman: &["ufw"],
        zypper: &["ufw"],
        brew: &[],
        pkg: &[],
    },
    BuiltinTool {
        tool: "firewalld",
        manual_only: false,
        apt: &["firewalld"],
        dnf: &["firewalld"],
        yum: &["firewalld"],
        apk: &[],
        pacman: &["firewalld"],
        zypper: &["firewalld"],
        brew: &[],
        pkg: &[],
    },
    BuiltinTool {
        tool: "sensors",
        manual_only: false,
        apt: &["lm-sensors"],
        dnf: &["lm_sensors"],
        yum: &["lm_sensors"],
        apk: &["lm_sensors"],
        pacman: &["lm_sensors"],
        zypper: &["sensors"],
        brew: &[],
        pkg: &[],
    },
    BuiltinTool {
        tool: "bash",
        manual_only: false,
        apt: &["bash"],
        dnf: &["bash"],
        yum: &["bash"],
        apk: &["bash"],
        pacman: &["bash"],
        zypper: &["bash"],
        brew: &["bash"],
        pkg: &["bash"],
    },
    BuiltinTool {
        tool: "crontab",
        manual_only: false,
        apt: &["cron"],
        dnf: &["cronie"],
        yum: &["cronie"],
        apk: &["dcron"],
        pacman: &["cronie"],
        zypper: &["cron"],
        brew: &[],
        pkg: &[],
    },
    BuiltinTool {
        tool: "lspci",
        manual_only: false,
        apt: &["pciutils"],
        dnf: &["pciutils"],
        yum: &["pciutils"],
        apk: &["pciutils"],
        pacman: &["pciutils"],
        zypper: &["pciutils"],
        brew: &[],
        pkg: &["pciutils"],
    },
    BuiltinTool {
        tool: "intel_gpu_top",
        manual_only: false,
        apt: &["intel-gpu-tools"],
        dnf: &["igt-gpu-tools"],
        yum: &["igt-gpu-tools"],
        // Alpine only ships `igt-gpu-tools` in edge/testing, not stable repos.
        apk: &[],
        pacman: &["igt-gpu-tools"],
        zypper: &["igt-gpu-tools"],
        brew: &[],
        pkg: &[],
    },
    BuiltinTool {
        tool: "gpasswd",
        manual_only: false,
        apt: &["passwd"],
        dnf: &["shadow-utils"],
        yum: &["shadow-utils"],
        apk: &["shadow"],
        pacman: &["shadow"],
        zypper: &["shadow"],
        brew: &[],
        pkg: &[],
    },
];

fn lookup_builtin(tool: &str) -> Option<&'static BuiltinTool> {
    BUILTIN_TOOLS.iter().find(|entry| entry.tool == tool)
}

fn normalize_os_label(raw: &str) -> &'static str {
    let lower = raw.trim().to_ascii_lowercase();
    if lower == "linux" {
        "linux"
    } else if lower == "darwin" || lower == "macos" {
        "macos"
    } else if lower == "freebsd" || lower == "bsd" {
        "freebsd"
    } else if lower == "windows"
        || lower.starts_with("mingw")
        || lower.starts_with("msys")
        || lower.starts_with("cygwin")
    {
        "windows"
    } else {
        "other"
    }
}

/// Builds a single-RTT non-root POSIX shell probe script inspecting target OS,
/// `/etc/os-release`, uid, available package managers, and all validated `deps`.
pub fn build_probe_script(deps: &[ManifestDependency]) -> Result<String, String> {
    validate_dependencies(deps)?;
    let tools: Vec<&str> = deps.iter().map(|d| d.tool.as_str()).collect();
    let tools_list = tools.join(" ");
    let mut script = String::from(
        "LC_ALL=C; export LC_ALL\n\
         PATH=\"$PATH:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin\"; export PATH\n\
         echo '### os'\n\
         uname -s 2>/dev/null\n\
         echo '### uid'\n\
         id -u 2>/dev/null\n\
         echo '### os_release'\n\
         cat /etc/os-release /usr/lib/os-release 2>/dev/null | grep -E '^(ID|ID_LIKE|PRETTY_NAME|VERSION_ID)=' | head -n 16\n\
         echo '### pm'\n\
         for pm in apt-get dnf yum apk pacman zypper brew pkg; do\n\
           command -v \"$pm\" >/dev/null 2>&1 && echo \"$pm\"\n\
         done\n\
         echo '### tools'\n",
    );
    if !tools_list.is_empty() {
        script.push_str(&format!(
            "for t in {tools_list}; do\n\
               if command -v \"$t\" >/dev/null 2>&1; then\n\
                 echo \"ok $t\"\n\
               else\n\
                 echo \"missing $t\"\n\
               fi\n\
             done\n"
        ));
    }
    script.push_str("echo '### checks'\n");
    if tools.contains(&"lsblk") {
        // Storage requires either `-J`/`--json` (util-linux >= 2.27) or
        // `-P`/`--pairs` together with `-p`/`--paths` (util-linux >= 2.23).
        // Use POSIX ERE token boundaries (`(^|[[:space:],])...($|[[:space:],])`)
        // so `--pairs` does not falsely satisfy `-p` on util-linux < 2.23.
        // BusyBox 1.38+ (e.g. Alpine Linux) ships a minimal `/bin/lsblk` stub
        // that lacks both flags and is cleanly replaced by installing `util-linux`.
        script.push_str(
            "if command -v lsblk >/dev/null 2>&1; then\n\
               _lsblk_h=$(lsblk --help 2>&1 || true)\n\
               if printf '%s\\n' \"$_lsblk_h\" | grep -qE -- '(^|[[:space:],])(-J|--json)($|[[:space:],])' || \\\n\
                  (printf '%s\\n' \"$_lsblk_h\" | grep -qE -- '(^|[[:space:],])(-P|--pairs)($|[[:space:],])' && \\\n\
                   printf '%s\\n' \"$_lsblk_h\" | grep -qE -- '(^|[[:space:],])(-p|--paths)($|[[:space:],])'); then\n\
                 echo 'lsblk ok'\n\
               elif printf '%s\\n' \"$_lsblk_h\" | grep -qi -- 'BusyBox' || \\\n\
                    ls -l \"$(command -v lsblk)\" 2>/dev/null | grep -qi -- 'busybox'; then\n\
                 echo 'lsblk busybox'\n\
               else\n\
                 echo 'lsblk outdated'\n\
               fi\n\
             fi\n",
        );
    }
    script.push_str("echo '### end'\ntrue");
    Ok(script)
}

fn unquote_os_release(raw: &str) -> String {
    let trimmed = raw.trim();
    if let Some(inner) = trimmed.strip_prefix('"').and_then(|s| s.strip_suffix('"')) {
        let mut out = String::with_capacity(inner.len());
        let mut chars = inner.chars();
        while let Some(ch) = chars.next() {
            if ch == '\\'
                && let Some(next) = chars.next()
            {
                out.push(next);
            } else {
                out.push(ch);
            }
        }
        return out;
    }
    if let Some(inner) = trimmed.strip_prefix('\'').and_then(|s| s.strip_suffix('\'')) {
        return inner.to_string();
    }
    trimmed.to_string()
}

fn parse_os_release_kv(lines: &[&str]) -> HashMap<String, String> {
    let mut map = HashMap::new();
    for line in lines {
        let Some((k, v)) = line.split_once('=') else {
            continue;
        };
        let key = k.trim();
        if !map.contains_key(key) {
            let val = unquote_os_release(v);
            if !val.is_empty() {
                map.insert(key.to_string(), val);
            }
        }
    }
    map
}

fn detect_package_manager(os: &str, found_pms: &[&str]) -> Option<PackageManager> {
    match os {
        "linux" => {
            for candidate in ["apt-get", "dnf", "yum", "apk", "pacman", "zypper"] {
                if found_pms.contains(&candidate) {
                    return PackageManager::from_str_opt(candidate);
                }
            }
            None
        }
        "macos" => {
            if found_pms.contains(&"brew") {
                Some(PackageManager::Brew)
            } else {
                None
            }
        }
        "freebsd" => {
            if found_pms.contains(&"pkg") {
                Some(PackageManager::Pkg)
            } else {
                None
            }
        }
        _ => None,
    }
}

fn resolve_packages(dep: &ManifestDependency, pm: PackageManager) -> Vec<String> {
    if let Some(custom) = dep.packages.get(pm.as_str()) {
        return custom.clone();
    }
    lookup_builtin(&dep.tool)
        .map(|entry| {
            entry
                .packages_for(pm)
                .iter()
                .map(|s| (*s).to_string())
                .collect()
        })
        .unwrap_or_default()
}

fn is_manual_only_tool(dep: &ManifestDependency) -> bool {
    dep.manual_only || lookup_builtin(&dep.tool).is_some_and(|entry| entry.manual_only)
}

fn is_recommended_in_group(dep: &ManifestDependency, pm: Option<PackageManager>) -> bool {
    match dep.group.as_deref() {
        Some("firewall") => matches!(
            (dep.tool.as_str(), pm),
            ("firewalld", Some(PackageManager::Dnf | PackageManager::Yum | PackageManager::Zypper))
                | ("ufw", Some(PackageManager::Apt | PackageManager::Apk | PackageManager::Pacman))
        ),
        Some("iperf") => dep.tool == "iperf3",
        _ => false,
    }
}

/// Builds a shell check verifying that every dotted APT package name has an
/// exact literal entry in `apt-cache pkgnames` so APT never falls back to regex
/// expansion (e.g. `l.b` matching hundreds of packages) while still permitting
/// legitimate versioned packages such as `python3.12`.
fn apt_dotted_exact_guard(pkgs: &[String]) -> Option<String> {
    let dotted: Vec<&str> = pkgs
        .iter()
        .map(String::as_str)
        .filter(|p| p.contains('.'))
        .collect();
    if dotted.is_empty() {
        return None;
    }
    let dotted_list = dotted.join(" ");
    Some(format!(
        "for _p in {dotted_list}; do apt-cache pkgnames \"$_p\" | grep -Fxq -- \"$_p\" || {{ echo \"Package not found: $_p\" >&2; exit 1; }}; done"
    ))
}

fn format_display_install(pm: PackageManager, pkgs: &[String], is_root: bool) -> String {
    let list = pkgs.join(" ");
    let sudo = if is_root { "" } else { "sudo " };
    match pm {
        PackageManager::Apt => {
            let guard = apt_dotted_exact_guard(pkgs)
                .map(|g| format!(" && {g}"))
                .unwrap_or_default();
            if is_root {
                format!("DEBIAN_FRONTEND=noninteractive apt-get update{guard} && DEBIAN_FRONTEND=noninteractive apt-get install -y -- {list}")
            } else {
                // `sudo env VAR=...` avoids requiring SETENV in restrictive sudoers configs.
                format!("sudo apt-get update{guard} && sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -- {list}")
            }
        }
        PackageManager::Dnf => format!("{sudo}dnf install -y -- {list}"),
        PackageManager::Yum => format!("{sudo}yum install -y -- {list}"),
        PackageManager::Apk => format!("{sudo}apk add --update -- {list}"),
        // Never run `pacman -Sy <pkg>`: Arch explicitly treats refreshing the
        // sync database without a full `-Syu` upgrade as an unsupported partial
        // upgrade that can break shared-library consumers.
        PackageManager::Pacman => format!("{sudo}pacman -S --noconfirm --needed -- {list}"),
        PackageManager::Zypper => format!("{sudo}zypper --non-interactive install -- {list}"),
        // Homebrew forbids root execution.
        PackageManager::Brew => format!("brew install {list}"),
        PackageManager::Pkg => format!("{sudo}pkg install -y -- {list}"),
    }
}

fn format_root_install_script(pm: PackageManager, pkgs: &[String]) -> Option<String> {
    if !pm.supports_auto_install() || pkgs.is_empty() {
        return None;
    }
    let list = pkgs.join(" ");
    Some(match pm {
        PackageManager::Apt => {
            let guard = apt_dotted_exact_guard(pkgs)
                .map(|g| format!("\n{g}"))
                .unwrap_or_default();
            format!(
                "set -e\nexport DEBIAN_FRONTEND=noninteractive\napt-get update{guard}\napt-get install -y -- {list}"
            )
        }
        PackageManager::Dnf => format!("set -e\ndnf install -y -- {list}"),
        PackageManager::Yum => format!("set -e\nyum install -y -- {list}"),
        PackageManager::Apk => format!("set -e\napk add --update -- {list}"),
        PackageManager::Pacman => format!("set -e\npacman -S --noconfirm --needed -- {list}"),
        PackageManager::Zypper => format!("set -e\nzypper --non-interactive install -- {list}"),
        PackageManager::Brew | PackageManager::Pkg => return None,
    })
}

fn format_upgrade_command(pm: PackageManager, pkgs: &[String], is_root: bool) -> String {
    let list = pkgs.join(" ");
    let sudo = if is_root { "" } else { "sudo " };
    match pm {
        PackageManager::Apt => {
            let guard = apt_dotted_exact_guard(pkgs)
                .map(|g| format!(" && {g}"))
                .unwrap_or_default();
            if is_root {
                format!("DEBIAN_FRONTEND=noninteractive apt-get update{guard} && DEBIAN_FRONTEND=noninteractive apt-get install --only-upgrade -y -- {list}")
            } else {
                format!("sudo apt-get update{guard} && sudo env DEBIAN_FRONTEND=noninteractive apt-get install --only-upgrade -y -- {list}")
            }
        }
        PackageManager::Dnf => format!("{sudo}dnf upgrade -y -- {list}"),
        PackageManager::Yum => format!("{sudo}yum update -y -- {list}"),
        PackageManager::Apk => format!("{sudo}apk add --upgrade --update -- {list}"),
        PackageManager::Pacman => format!("{sudo}pacman -Syu -- {list}"),
        PackageManager::Zypper => format!("{sudo}zypper update -- {list}"),
        PackageManager::Brew => format!("brew upgrade {list}"),
        PackageManager::Pkg => format!("{sudo}pkg upgrade -y -- {list}"),
    }
}

fn manual_note_for(dep: &ManifestDependency, host: &HostEnv, pkgs: &[String], lang: Lang) -> Option<String> {
    if dep.tool == "zpool" {
        return Some(
            pick_zh_tw(
                lang,
                "OpenZFS requires kernel modules (DKMS) and distro-specific repositories; install manually.",
                "ZFS 涉及内核模块 (DKMS) 及发行版软件源配置，请手动确认后安装。",
                "ZFS 涉及核心模組 (DKMS) 及發行版軟體源設定，請手動確認後安裝。",
            )
            .to_string(),
        );
    }
    if host.os == "macos" {
        return Some(
            pick_zh_tw(
                lang,
                "Homebrew must not run as root; copy and run in terminal.",
                "Homebrew 不允许以 root 执行，请复制命令后在终端中运行。",
                "Homebrew 不允許以 root 執行，請複製命令後在終端機中執行。",
            )
            .to_string(),
        );
    }
    if host.os == "freebsd" {
        return Some(
            pick_zh_tw(
                lang,
                "Automatic package install is not enabled on FreeBSD; copy and run in terminal.",
                "FreeBSD 暂不自动安装软件包，请复制命令后在终端中运行。",
                "FreeBSD 暫不自動安裝套件，請複製命令後在終端機中執行。",
            )
            .to_string(),
        );
    }
    if host.package_manager.is_none() {
        return Some(
            pick_zh_tw(
                lang,
                "No supported package manager detected on this host.",
                "未在此主机上检测到受支持的包管理器。",
                "未在此主機上偵測到受支援的套件管理器。",
            )
            .to_string(),
        );
    }
    if pkgs.is_empty() {
        return Some(
            pick_zh_tw(
                lang,
                "No package mapping available for this distribution.",
                "当前发行版没有此工具的软件包映射。",
                "目前發行版沒有此工具的套件對應。",
            )
            .to_string(),
        );
    }
    if dep.manual_only {
        return Some(
            pick_zh_tw(
                lang,
                "Requires manual installation in terminal.",
                "需要在终端中手动安装。",
                "需要在終端機中手動安裝。",
            )
            .to_string(),
        );
    }
    None
}

/// Parses stdout from [`build_probe_script`] into a structured [`DepCheckReport`].
///
/// Fails cleanly if expected probe section markers are missing (e.g. non-POSIX
/// Windows `cmd.exe` or broken transport) so callers never display false-positive
/// missing-dependency warnings.
pub fn parse_probe_output(
    deps: &[ManifestDependency],
    stdout: &str,
    locale: &str,
) -> Result<DepCheckReport, String> {
    validate_dependencies(deps)?;
    let lang = Lang::from_tag(locale);

    let mut sections: HashMap<&str, Vec<&str>> = HashMap::new();
    let mut current: Option<&str> = None;
    for raw_line in stdout.lines() {
        let line = raw_line.trim();
        if let Some(name) = line.strip_prefix("### ") {
            let key = name.trim();
            current = Some(key);
            sections.entry(key).or_default();
            continue;
        }
        if !line.is_empty()
            && let Some(sec) = current
        {
            sections.entry(sec).or_default().push(line);
        }
    }

    if !sections.contains_key("tools") {
        return Err("dependency probe output missing expected `### tools` section".into());
    }
    if !sections.contains_key("end") {
        return Err("dependency probe output truncated (missing `### end` marker)".into());
    }

    let os_raw = sections
        .get("os")
        .and_then(|v| v.first())
        .copied()
        .unwrap_or("")
        .to_string();
    let os = normalize_os_label(&os_raw).to_string();
    let is_root = sections
        .get("uid")
        .and_then(|v| v.first())
        .and_then(|s| s.parse::<u32>().ok())
        == Some(0);

    let os_rel = sections
        .get("os_release")
        .map(|lines| parse_os_release_kv(lines))
        .unwrap_or_default();
    let distro_id = os_rel.get("ID").map(|s| s.to_ascii_lowercase());
    let distro_name = os_rel
        .get("PRETTY_NAME")
        .cloned()
        .or_else(|| {
            distro_id.as_ref().map(|id| match os_rel.get("VERSION_ID") {
                Some(ver) => format!("{id} {ver}"),
                None => id.clone(),
            })
        })
        .unwrap_or_else(|| match os.as_str() {
            "macos" => "macOS".into(),
            "freebsd" => "FreeBSD".into(),
            "windows" => "Windows".into(),
            _ if !os_raw.is_empty() => os_raw.clone(),
            _ => "Unknown".into(),
        });

    let found_pms: Vec<&str> = sections.get("pm").cloned().unwrap_or_default();
    let package_manager = detect_package_manager(&os, &found_pms);
    let can_auto_install = package_manager.is_some_and(PackageManager::supports_auto_install);

    let host = HostEnv {
        os,
        os_raw,
        distro_id,
        distro_name,
        package_manager,
        is_root,
        can_auto_install,
    };

    let mut present: HashSet<&str> = HashSet::new();
    for line in sections.get("tools").into_iter().flatten() {
        if let Some(tool) = line.strip_prefix("ok ") {
            present.insert(tool.trim());
        }
    }

    let mut outdated_tools: HashMap<&str, String> = HashMap::new();
    let mut busybox_notes: HashMap<&str, String> = HashMap::new();
    for line in sections.get("checks").into_iter().flatten() {
        if *line == "lsblk busybox" {
            // BusyBox's minimal `lsblk` applet is not util-linux; treat as Missing
            // so hosts like Alpine Linux can one-click install `util-linux` to replace it.
            present.remove("lsblk");
            busybox_notes.insert(
                "lsblk",
                pick_zh_tw(
                    lang,
                    "BusyBox lsblk lacks -J/-P output; install util-linux to replace it.",
                    "当前 lsblk 为 BusyBox 精简版（不支持 -J/-P 输出），安装 util-linux 即可替换。",
                    "目前 lsblk 為 BusyBox 精簡版（不支援 -J/-P 輸出），安裝 util-linux 即可取代。",
                )
                .to_string(),
            );
        } else if *line == "lsblk outdated" {
            outdated_tools.insert(
                "lsblk",
                pick_zh_tw(
                    lang,
                    "Installed lsblk is too old (lacks -J/-P output; requires util-linux >= 2.23).",
                    "已安装的 lsblk 版本过老（不支持 -J/-P 输出，需要 util-linux >= 2.23）。",
                    "已安裝的 lsblk 版本過舊（不支援 -J/-P 輸出，需要 util-linux >= 2.23）。",
                )
                .to_string(),
            );
        }
    }

    let applicable: Vec<&ManifestDependency> = deps
        .iter()
        .filter(|d| d.applies_to_os(&host.os))
        .collect();

    let mut satisfied_groups: HashSet<&str> = HashSet::new();
    for dep in &applicable {
        if let Some(group) = dep.group.as_deref()
            && present.contains(dep.tool.as_str())
            && !outdated_tools.contains_key(dep.tool.as_str())
        {
            satisfied_groups.insert(group);
        }
    }

    // For macOS/FreeBSD without the PM on PATH, still resolve brew/pkg package names
    // for copyable manual hints.
    let hint_pm = host.package_manager.or(match host.os.as_str() {
        "macos" => Some(PackageManager::Brew),
        "freebsd" => Some(PackageManager::Pkg),
        _ => None,
    });

    let mut items = Vec::with_capacity(applicable.len());
    for dep in &applicable {
        let status = if let Some(reason) = outdated_tools.get(dep.tool.as_str()) {
            DepStatus::Outdated { reason: reason.clone() }
        } else if present.contains(dep.tool.as_str()) {
            DepStatus::Installed
        } else {
            DepStatus::Missing
        };

        let packages = hint_pm
            .map(|pm| resolve_packages(dep, pm))
            .unwrap_or_default();

        let group_satisfied = dep
            .group
            .as_deref()
            .is_some_and(|g| satisfied_groups.contains(g));

        let tool_manual = is_manual_only_tool(dep);
        let manual_only = match status {
            DepStatus::Installed => false,
            DepStatus::Outdated { .. } => true,
            DepStatus::Missing => {
                tool_manual || !host.can_auto_install || packages.is_empty()
            }
        };

        let manual_command = match (&status, hint_pm) {
            (DepStatus::Outdated { .. }, Some(pm)) if !packages.is_empty() => {
                Some(format_upgrade_command(pm, &packages, host.is_root))
            }
            (DepStatus::Missing, Some(pm)) if !packages.is_empty() => {
                Some(format_display_install(pm, &packages, host.is_root))
            }
            _ => None,
        };

        let note = match &status {
            DepStatus::Outdated { reason } => Some(reason.clone()),
            DepStatus::Missing if manual_only => match (
                busybox_notes.get(dep.tool.as_str()),
                manual_note_for(dep, &host, &packages, lang),
            ) {
                (Some(bb), Some(manual)) => Some(format!("{bb} {manual}")),
                (Some(bb), None) => Some(bb.clone()),
                (None, manual) => manual,
            },
            DepStatus::Missing => busybox_notes.get(dep.tool.as_str()).cloned(),
            _ => None,
        };

        items.push(DepItemReport {
            tool: dep.tool.clone(),
            required: dep.required,
            group: dep.group.clone(),
            group_satisfied,
            recommended: is_recommended_in_group(dep, host.package_manager),
            purpose: dep.purpose_for(locale),
            status,
            packages,
            manual_only,
            manual_command,
            note,
        });
    }

    Ok(summarize_report(host, items))
}

/// Parses Windows `PATHEXT` entries into deduplicated lowercase extensions
/// (each prefixed with `.`), falling back to `.com;.exe;.bat;.cmd` when empty
/// or containing only blank/bare-dot segments.
fn parse_windows_pathext(pathext_env: Option<&str>) -> Vec<String> {
    const DEFAULTS: [&str; 4] = [".com", ".exe", ".bat", ".cmd"];
    let mut exts = Vec::new();
    if let Some(raw) = pathext_env {
        for part in raw.split(';') {
            let trimmed = part.trim().trim_start_matches('.');
            if trimmed.is_empty() {
                continue;
            }
            let ext = format!(".{}", trimmed.to_ascii_lowercase());
            if !exts.contains(&ext) {
                exts.push(ext);
            }
        }
    }
    if exts.is_empty() {
        DEFAULTS.iter().map(|s| (*s).to_string()).collect()
    } else {
        exts
    }
}

/// Searches `PATH` + `PATHEXT` (Windows convention, defaulting to
/// `.COM;.EXE;.BAT;.CMD`) for an executable matching `tool` without spawning a
/// shell subprocess.
fn find_tool_in_windows_path(
    tool: &str,
    path_env: Option<&std::ffi::OsStr>,
    pathext_env: Option<&str>,
) -> bool {
    if tool.trim().is_empty() {
        return false;
    }
    let Some(path_env) = path_env else {
        return false;
    };
    let exts = parse_windows_pathext(pathext_env);
    let tool_lower = tool.to_ascii_lowercase();
    let has_known_ext = exts.iter().any(|ext| tool_lower.ends_with(ext));
    for dir in std::env::split_paths(path_env) {
        if dir.as_os_str().is_empty() {
            continue;
        }
        if has_known_ext {
            if dir.join(tool).is_file() {
                return true;
            }
            #[cfg(not(windows))]
            if tool_lower != tool && dir.join(&tool_lower).is_file() {
                return true;
            }
            continue;
        }
        for ext in &exts {
            if dir.join(format!("{tool}{ext}")).is_file() {
                return true;
            }
            // Case-insensitive Windows filesystems already match `.EXE` above;
            // only check uppercase on case-sensitive platforms (e.g. Unix tests).
            #[cfg(not(windows))]
            {
                let upper = ext.to_ascii_uppercase();
                if upper != *ext && dir.join(format!("{tool}{upper}")).is_file() {
                    return true;
                }
            }
        }
    }
    false
}

/// Probes declared dependencies on Windows using a caller-supplied availability
/// predicate (e.g. native `PATH`/`PATHEXT` lookup), reporting actual
/// `Installed` vs `Missing` status and `group_satisfied` parity without a POSIX
/// shell.
pub fn probe_windows_report_with<F>(
    deps: &[ManifestDependency],
    os_raw: &str,
    distro_name: &str,
    locale: &str,
    mut is_installed: F,
) -> Result<DepCheckReport, String>
where
    F: FnMut(&str) -> bool,
{
    validate_dependencies(deps)?;
    let os = normalize_os_label(os_raw).to_string();
    let host = HostEnv {
        os: os.clone(),
        os_raw: os_raw.to_string(),
        distro_id: None,
        distro_name: distro_name.to_string(),
        package_manager: None,
        is_root: false,
        can_auto_install: false,
    };
    let lang = Lang::from_tag(locale);
    let applicable: Vec<&ManifestDependency> =
        deps.iter().filter(|d| d.applies_to_os(&os)).collect();
    let statuses: Vec<DepStatus> = applicable
        .iter()
        .map(|dep| {
            if is_installed(&dep.tool) {
                DepStatus::Installed
            } else {
                DepStatus::Missing
            }
        })
        .collect();
    let satisfied_groups: HashSet<&str> = applicable
        .iter()
        .zip(statuses.iter())
        .filter_map(|(dep, st)| {
            matches!(st, DepStatus::Installed)
                .then_some(dep.group.as_deref())
                .flatten()
        })
        .collect();
    let items: Vec<DepItemReport> = applicable
        .into_iter()
        .zip(statuses)
        .map(|(dep, status)| {
            let group_satisfied = dep
                .group
                .as_deref()
                .is_some_and(|g| satisfied_groups.contains(g));
            let note = match status {
                DepStatus::Missing => manual_note_for(dep, &host, &[], lang),
                _ => None,
            };
            let manual_only = !matches!(status, DepStatus::Installed);
            DepItemReport {
                tool: dep.tool.clone(),
                required: dep.required,
                group: dep.group.clone(),
                group_satisfied,
                recommended: false,
                purpose: dep.purpose_for(locale),
                status,
                packages: Vec::new(),
                manual_only,
                manual_command: None,
                note,
            }
        })
        .collect();
    Ok(summarize_report(host, items))
}

/// Probes declared dependencies locally on a native Windows host via `PATH` +
/// `PATHEXT` (never falsely reporting installed executables as missing).
pub fn probe_local_windows(
    deps: &[ManifestDependency],
    locale: &str,
) -> Result<DepCheckReport, String> {
    let path_env = std::env::var_os("PATH");
    let pathext_env = std::env::var("PATHEXT").ok();
    probe_windows_report_with(deps, "windows", "Windows", locale, |tool| {
        find_tool_in_windows_path(tool, path_env.as_deref(), pathext_env.as_deref())
    })
}

fn summarize_report(host: HostEnv, items: Vec<DepItemReport>) -> DepCheckReport {
    let mut missing_required_count = 0u32;
    let mut outdated_required_count = 0u32;
    let mut missing_optional_count = 0u32;
    let mut counted_req_groups: HashSet<&str> = HashSet::new();

    for item in &items {
        if item.group_satisfied {
            continue;
        }
        match item.status {
            DepStatus::Installed => {}
            DepStatus::Outdated { .. } => {
                if item.required {
                    if let Some(g) = item.group.as_deref() {
                        if counted_req_groups.insert(g) {
                            outdated_required_count += 1;
                        }
                    } else {
                        outdated_required_count += 1;
                    }
                }
            }
            DepStatus::Missing => {
                if item.required {
                    if let Some(g) = item.group.as_deref() {
                        if counted_req_groups.insert(g) {
                            missing_required_count += 1;
                        }
                    } else {
                        missing_required_count += 1;
                    }
                } else if !item.manual_only {
                    missing_optional_count += 1;
                }
            }
        }
    }

    DepCheckReport {
        host,
        items,
        missing_required_count,
        outdated_required_count,
        missing_optional_count,
    }
}

/// Plans an installation command and optional non-interactive root script for
/// `selected_tools` against a probed [`DepCheckReport`].
///
/// Deduplicates shared packages (e.g. `lsblk` + `wipefs` -> `util-linux`) and
/// re-validates every package name strictly before constructing shell text.
pub fn plan_install(
    report: &DepCheckReport,
    selected_tools: &[String],
) -> Result<DepInstallPlan, String> {
    if selected_tools.is_empty() {
        return Err("no dependencies selected".into());
    }
    let pm = report.host.package_manager.or(match report.host.os.as_str() {
        "macos" => Some(PackageManager::Brew),
        "freebsd" => Some(PackageManager::Pkg),
        _ => None,
    });
    let Some(pm) = pm else {
        return Err("no supported package manager available on this host".into());
    };

    let mut seen_tools = HashSet::new();
    let mut seen_pkgs = HashSet::new();
    let mut packages = Vec::new();
    let mut any_manual_only = false;

    for raw_tool in selected_tools {
        validate_tool_name(raw_tool)?;
        if !seen_tools.insert(raw_tool.as_str()) {
            continue;
        }
        let Some(item) = report.items.iter().find(|i| i.tool == *raw_tool) else {
            return Err(format!("tool `{raw_tool}` is not declared for this host"));
        };
        if !matches!(item.status, DepStatus::Missing) {
            return Err(format!("tool `{raw_tool}` is not installable in its current state"));
        }
        if item.packages.is_empty() {
            return Err(format!(
                "no package mapping for `{raw_tool}` on `{}`",
                pm.as_str()
            ));
        }
        if item.manual_only {
            any_manual_only = true;
        }
        for pkg in &item.packages {
            validate_package_name(pkg)?;
            if seen_pkgs.insert(pkg.as_str()) {
                packages.push(pkg.clone());
            }
        }
    }

    if packages.is_empty() {
        return Err("no packages resolved for selection".into());
    }

    let can_auto = report.host.can_auto_install && !any_manual_only;
    let display_command = format_display_install(pm, &packages, report.host.is_root);
    let root_script = if can_auto {
        format_root_install_script(pm, &packages)
    } else {
        None
    };

    Ok(DepInstallPlan {
        packages,
        display_command,
        root_script,
        can_auto_install: can_auto,
    })
}

/// Strictly validates and builds an automated root installation plan directly
/// from a plugin's validated manifest dependencies and probed [`HostEnv`].
///
/// Rejects any undeclared tool, manual-only tool, or unsupported package manager.
pub fn plan_auto_install_from_manifest(
    deps: &[ManifestDependency],
    host: &HostEnv,
    selected_tools: &[String],
) -> Result<DepInstallPlan, String> {
    validate_dependencies(deps)?;
    if selected_tools.is_empty() {
        return Err("no dependencies selected".into());
    }
    if !host.can_auto_install {
        return Err("automated dependency installation is not supported on this host".into());
    }
    let Some(pm) = host.package_manager else {
        return Err("no supported package manager detected".into());
    };
    if !pm.supports_auto_install() {
        return Err(format!("package manager `{}` is manual-only", pm.as_str()));
    }

    let mut seen_tools = HashSet::new();
    let mut seen_pkgs = HashSet::new();
    let mut packages = Vec::new();

    for raw_tool in selected_tools {
        validate_tool_name(raw_tool)?;
        if !seen_tools.insert(raw_tool.as_str()) {
            continue;
        }
        let Some(dep) = deps
            .iter()
            .find(|d| d.tool == *raw_tool && d.applies_to_os(&host.os))
        else {
            return Err(format!(
                "tool `{raw_tool}` is not declared in this plugin's manifest for `{}`",
                host.os
            ));
        };
        if is_manual_only_tool(dep) {
            return Err(format!("tool `{raw_tool}` requires manual installation"));
        }
        let resolved = resolve_packages(dep, pm);
        if resolved.is_empty() {
            return Err(format!(
                "no package mapping for `{raw_tool}` on `{}`",
                pm.as_str()
            ));
        }
        for pkg in resolved {
            validate_package_name(&pkg)?;
            if seen_pkgs.insert(pkg.clone()) {
                packages.push(pkg);
            }
        }
    }

    if packages.is_empty() {
        return Err("no packages resolved for selection".into());
    }

    let display_command = format_display_install(pm, &packages, host.is_root);
    let root_script = format_root_install_script(pm, &packages)
        .ok_or_else(|| "failed to build root install script".to_string())?;

    Ok(DepInstallPlan {
        packages,
        display_command,
        root_script: Some(root_script),
        can_auto_install: true,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn dep(tool: &str, required: bool) -> ManifestDependency {
        ManifestDependency {
            tool: tool.into(),
            required,
            group: None,
            os: vec!["linux".into()],
            purpose: None,
            packages: BTreeMap::new(),
            manual_only: false,
        }
    }

    #[test]
    fn validates_tool_and_package_names_strictly() {
        assert!(validate_tool_name("smartctl").is_ok());
        assert!(validate_tool_name("mkfs.ext4").is_ok());
        assert!(validate_tool_name("intel_gpu_top").is_ok());
        assert!(validate_tool_name("g++").is_ok());

        for bad in ["", "-rf", "../lsblk", "ls;rm", "a b", "foo/bar", "a$b"] {
            assert!(validate_tool_name(bad).is_err(), "tool `{bad}` should fail");
        }
        for bad in ["", "-y", "pkg;id", "pkg$(id)", "a b", "a/b", "pkg..1", "pkg:amd64"] {
            assert!(validate_package_name(bad).is_err(), "pkg `{bad}` should fail");
        }
        assert!(validate_package_name("util-linux").is_ok());
        assert!(validate_package_name("lm_sensors").is_ok());
        assert!(validate_package_name("g++").is_ok());
    }

    #[test]
    fn parses_debian_probe_and_deduplicates_packages() {
        let deps = vec![
            dep("lsblk", true),
            dep("sfdisk", false),
            dep("wipefs", false),
            dep("smartctl", false),
            dep("zpool", false),
        ];
        let stdout = "\
### os
Linux
### uid
1000
### os_release
PRETTY_NAME=\"Debian GNU/Linux 12 (bookworm)\"
ID=debian
VERSION_ID=\"12\"
### pm
apt-get
### tools
missing lsblk
missing sfdisk
missing wipefs
missing smartctl
missing zpool
### checks
### end
";
        let report = parse_probe_output(&deps, stdout, "en").expect("parse");
        assert_eq!(report.host.os, "linux");
        assert_eq!(report.host.distro_id.as_deref(), Some("debian"));
        assert_eq!(report.host.package_manager, Some(PackageManager::Apt));
        assert!(!report.host.is_root);
        assert!(report.host.can_auto_install);
        assert_eq!(report.missing_required_count, 1);
        // sfdisk, wipefs, smartctl = 3 (zpool is manual_only so excluded from optional banner count)
        assert_eq!(report.missing_optional_count, 3);

        let zpool_item = report.items.iter().find(|i| i.tool == "zpool").unwrap();
        assert!(zpool_item.manual_only);
        assert!(zpool_item.manual_command.as_deref().unwrap().contains("zfsutils-linux"));

        // lsblk + wipefs both map to util-linux on Debian; sfdisk maps to fdisk.
        let plan = plan_install(
            &report,
            &["lsblk".into(), "wipefs".into(), "sfdisk".into(), "smartctl".into()],
        )
        .expect("plan");
        assert_eq!(plan.packages, vec!["util-linux", "fdisk", "smartmontools"]);
        assert!(plan.can_auto_install);
        assert_eq!(
            plan.display_command,
            "sudo apt-get update && sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -- util-linux fdisk smartmontools"
        );
        assert!(plan.root_script.as_deref().unwrap().contains("apt-get install -y -- util-linux fdisk smartmontools"));

        // Verify malicious apt uninstall modifiers (`-`) and ERE regex patterns (`.+`, trailing `.`) are blocked.
        for bad_pkg in [
            "openssh-server-",
            "sudo-",
            "a.+",
            "a.+-",
            "foo.",
            "foo_",
            "a..b",
            "a.-b",
            "-rf",
            "pkg;id",
        ] {
            assert!(
                validate_package_name(bad_pkg).is_err(),
                "expected malicious package name `{bad_pkg}` to be rejected"
            );
        }
        for good_pkg in ["g++", "libsigc++", "python3.12", "libssl3.0", "util-linux", "lm_sensors"] {
            assert!(
                validate_package_name(good_pkg).is_ok(),
                "expected valid package name `{good_pkg}` to be accepted"
            );
        }
        // Alpine `apk` refreshes package indexes with `--update`.
        let alpine_host = HostEnv {
            os: "linux".into(),
            os_raw: "Linux".into(),
            distro_id: Some("alpine".into()),
            distro_name: "Alpine Linux".into(),
            package_manager: Some(PackageManager::Apk),
            is_root: true,
            can_auto_install: true,
        };
        let apk_plan = plan_auto_install_from_manifest(&deps, &alpine_host, &["smartctl".into()])
            .expect("alpine plan");
        assert_eq!(apk_plan.display_command, "apk add --update -- smartmontools");
        assert!(apk_plan.root_script.as_deref().unwrap().contains("apk add --update -- smartmontools"));

        // lsblk probe requires `-J/--json` OR both `-P/--pairs` and `-p/--paths`.
        let probe_script = build_probe_script(&deps).expect("probe script");
        assert!(probe_script.contains("(-p|--paths)"));
    }

    #[test]
    fn distinguishes_outdated_lsblk_from_missing() {
        let deps = vec![dep("lsblk", true), dep("smartctl", false)];
        let stdout = "\
### os
Linux
### uid
0
### os_release
ID=centos
PRETTY_NAME=\"CentOS release 6.10\"
### pm
yum
### tools
ok lsblk
missing smartctl
### checks
lsblk outdated
### end
";
        let report = parse_probe_output(&deps, stdout, "zh").expect("parse");
        assert_eq!(report.outdated_required_count, 1);
        assert_eq!(report.missing_required_count, 0);
        let lsblk = report.items.iter().find(|i| i.tool == "lsblk").unwrap();
        assert!(matches!(lsblk.status, DepStatus::Outdated { .. }));
        assert!(lsblk.manual_only);
        assert_eq!(lsblk.manual_command.as_deref(), Some("yum update -y -- util-linux"));
        // Outdated tools cannot be passed into install plan.
        assert!(plan_install(&report, &["lsblk".into()]).is_err());
    }

    #[test]
    fn firewall_group_recommendation_and_satisfaction() {
        let mut ufw = dep("ufw", true);
        ufw.group = Some("firewall".into());
        let mut fwd = dep("firewalld", true);
        fwd.group = Some("firewall".into());
        let deps = vec![ufw, fwd];

        let missing_fedora = "\
### os
Linux
### uid
0
### os_release
ID=fedora
PRETTY_NAME=\"Fedora Linux 41\"
### pm
dnf
### tools
missing ufw
missing firewalld
### checks
### end
";
        let rep = parse_probe_output(&deps, missing_fedora, "en").expect("parse");
        assert_eq!(rep.missing_required_count, 1); // counted once for the group!
        assert!(rep.items.iter().find(|i| i.tool == "firewalld").unwrap().recommended);
        assert!(!rep.items.iter().find(|i| i.tool == "ufw").unwrap().recommended);

        let installed_ufw = "\
### os
Linux
### uid
0
### os_release
ID=ubuntu
PRETTY_NAME=\"Ubuntu 24.04\"
### pm
apt-get
### tools
ok ufw
missing firewalld
### checks
### end
";
        let rep_ok = parse_probe_output(&deps, installed_ufw, "en").expect("parse");
        assert_eq!(rep_ok.missing_required_count, 0);
        assert!(rep_ok.items.iter().all(|i| i.group_satisfied));
    }

    #[test]
    fn macos_brew_is_manual_only_and_filters_linux_only_deps() {
        let mut smart = dep("smartctl", false);
        smart.os = vec!["linux".into(), "macos".into()];
        let deps = vec![dep("lsblk", true), smart];
        let stdout = "\
### os
Darwin
### uid
501
### os_release
### pm
brew
### tools
missing lsblk
missing smartctl
### checks
### end
";
        let rep = parse_probe_output(&deps, stdout, "en").expect("parse");
        assert_eq!(rep.host.os, "macos");
        assert_eq!(rep.host.package_manager, Some(PackageManager::Brew));
        assert!(!rep.host.can_auto_install);
        // Linux-only lsblk is filtered out on macOS.
        assert_eq!(rep.items.len(), 1);
        assert_eq!(rep.items[0].tool, "smartctl");
        assert!(rep.items[0].manual_only);
        assert_eq!(rep.items[0].manual_command.as_deref(), Some("brew install smartmontools"));

        let plan = plan_install(&rep, &["smartctl".into()]).expect("manual plan");
        assert!(!plan.can_auto_install);
        assert!(plan.root_script.is_none());
        assert_eq!(plan.display_command, "brew install smartmontools");
        assert!(plan_auto_install_from_manifest(&deps, &rep.host, &["smartctl".into()]).is_err());
    }

    #[test]
    fn rejects_non_posix_truncated_or_empty_probe_output() {
        let deps = vec![dep("lsblk", true)];
        assert!(parse_probe_output(&deps, "", "en").is_err());
        assert!(parse_probe_output(&deps, "'uname' is not recognized", "en").is_err());
        // Truncated stdout after `### tools` (missing `### end`) must be rejected so
        // partial output is never cached as missing tools or missed BusyBox checks.
        let truncated = "### os\nLinux\n### uid\n0\n### pm\napk\n### tools\nok lsblk\n";
        assert!(parse_probe_output(&deps, truncated, "en").is_err());
    }

    #[test]
    fn apt_dotted_package_adds_exact_match_guard_in_all_commands() {
        let mut py = dep("python3.12", true);
        py.packages.insert("apt".into(), vec!["python3.12".into()]);
        let deps = vec![py];
        let stdout = "\
### os
Linux
### uid
0
### os_release
ID=debian
PRETTY_NAME=\"Debian 12\"
### pm
apt-get
### tools
missing python3.12
### checks
### end
";
        let rep = parse_probe_output(&deps, stdout, "en").expect("parse");
        let plan = plan_install(&rep, &["python3.12".into()]).expect("plan");
        assert!(plan.display_command.contains("apt-cache pkgnames \"$_p\" | grep -Fxq -- \"$_p\""));
        assert!(plan.root_script.as_deref().unwrap().contains("apt-cache pkgnames \"$_p\" | grep -Fxq -- \"$_p\""));
        let upg = format_upgrade_command(PackageManager::Apt, &["python3.12".into()], false);
        assert!(upg.contains("apt-cache pkgnames \"$_p\" | grep -Fxq -- \"$_p\""));
    }

    #[test]
    fn iperf_group_accepts_v2_and_recommends_iperf3() {
        let mut v3 = dep("iperf3", true);
        v3.group = Some("iperf".into());
        let mut v2 = dep("iperf", true);
        v2.group = Some("iperf".into());
        let deps = vec![v3, v2];

        let only_v2 = "\
### os
Linux
### uid
0
### os_release
ID=debian
PRETTY_NAME=\"Debian 12\"
### pm
apt-get
### tools
missing iperf3
ok iperf
### checks
### end
";
        let rep_v2 = parse_probe_output(&deps, only_v2, "en").expect("parse");
        assert_eq!(rep_v2.missing_required_count, 0);
        assert!(rep_v2.items.iter().all(|i| i.group_satisfied));

        let none = only_v2.replace("ok iperf", "missing iperf");
        let rep_none = parse_probe_output(&deps, &none, "en").expect("parse");
        assert_eq!(rep_none.missing_required_count, 1);
        assert!(rep_none.items.iter().find(|i| i.tool == "iperf3").unwrap().recommended);
        assert!(!rep_none.items.iter().find(|i| i.tool == "iperf").unwrap().recommended);
    }

    #[test]
    fn supports_all_linux_package_managers_and_custom_overrides() {
        let mut custom = dep("mytool", true);
        custom.packages.insert("pacman".into(), vec!["my-custom-pkg".into()]);
        custom.purpose = Some(json!({"en": "Custom helper", "zh": "自定义工具"}));
        let deps = vec![custom, dep("sensors", false)];
        let stdout = "\
### os
Linux
### uid
0
### os_release
ID=arch
PRETTY_NAME=\"Arch Linux\"
### pm
pacman
### tools
missing mytool
missing sensors
### checks
### end
";
        let rep = parse_probe_output(&deps, stdout, "zh").expect("parse");
        assert_eq!(rep.items[0].purpose.as_deref(), Some("自定义工具"));
        let plan = plan_auto_install_from_manifest(
            &deps,
            &rep.host,
            &["mytool".into(), "sensors".into()],
        )
        .expect("plan");
        assert_eq!(plan.packages, vec!["my-custom-pkg", "lm_sensors"]);
        assert_eq!(
            plan.display_command,
            "pacman -S --noconfirm --needed -- my-custom-pkg lm_sensors"
        );
    }

    #[test]
    fn auto_install_rejects_undeclared_and_manual_only_tools() {
        let deps = vec![dep("smartctl", false), dep("zpool", false)];
        let host = HostEnv {
            os: "linux".into(),
            os_raw: "Linux".into(),
            distro_id: Some("debian".into()),
            distro_name: "Debian 12".into(),
            package_manager: Some(PackageManager::Apt),
            is_root: true,
            can_auto_install: true,
        };
        assert!(plan_auto_install_from_manifest(&deps, &host, &["bash".into()]).is_err());
        assert!(plan_auto_install_from_manifest(&deps, &host, &["zpool".into()]).is_err());
        assert!(plan_auto_install_from_manifest(&deps, &host, &["smartctl".into()]).is_ok());
    }

    #[test]
    fn alpine_busybox_lsblk_is_auto_installable_missing_and_apk_upgrade_uses_add_upgrade() {
        let deps = vec![dep("lsblk", true)];
        let busybox_stdout = "\
### os
Linux
### uid
1000
### os_release
ID=alpine
PRETTY_NAME=\"Alpine Linux v3.25\"
### pm
apk
### tools
ok lsblk
### checks
lsblk busybox
### end
";
        let rep = parse_probe_output(&deps, busybox_stdout, "en").expect("parse");
        assert_eq!(rep.missing_required_count, 1);
        assert_eq!(rep.outdated_required_count, 0);
        let lsblk = &rep.items[0];
        assert_eq!(lsblk.status, DepStatus::Missing);
        assert!(!lsblk.manual_only);
        assert_eq!(lsblk.packages, vec!["util-linux"]);
        assert!(lsblk.note.as_deref().unwrap_or("").contains("BusyBox"));
        let plan = plan_install(&rep, &["lsblk".into()]).expect("plan");
        assert!(plan.can_auto_install);
        assert_eq!(plan.display_command, "sudo apk add --update -- util-linux");

        let outdated_stdout = busybox_stdout.replace("lsblk busybox", "lsblk outdated");
        let outdated = parse_probe_output(&deps, &outdated_stdout, "en").expect("parse");
        assert_eq!(outdated.outdated_required_count, 1);
        assert_eq!(
            outdated.items[0].manual_command.as_deref(),
            Some("sudo apk add --upgrade --update -- util-linux")
        );

        // BusyBox host without a supported package manager preserves both the BusyBox reason and manual note.
        let no_pm_stdout = busybox_stdout.replace("apk\n", "");
        let no_pm = parse_probe_output(&deps, &no_pm_stdout, "en").expect("parse");
        assert!(no_pm.items[0].manual_only);
        let no_pm_note = no_pm.items[0].note.as_deref().unwrap_or("");
        assert!(no_pm_note.contains("BusyBox"), "note={no_pm_note}");
        assert!(no_pm_note.contains("No supported package manager"), "note={no_pm_note}");
    }

    #[cfg(unix)]
    #[test]
    fn lsblk_probe_script_uses_token_boundaries_so_pairs_does_not_match_short_p() {
        use std::os::unix::fs::PermissionsExt;
        use std::process::Command;

        let deps = vec![dep("lsblk", true)];
        let script = build_probe_script(&deps).expect("probe script");

        let run_with_stub = |body: &str| -> String {
            let dir = tempfile::tempdir().expect("tempdir");
            let stub = dir.path().join("lsblk");
            std::fs::write(&stub, format!("#!/bin/sh\n{body}\n")).expect("write stub");
            std::fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o755))
                .expect("chmod");
            let orig_path = std::env::var("PATH").unwrap_or_default();
            let path = format!("{}:{orig_path}", dir.path().display());
            let out = Command::new("/bin/sh")
                .arg("-c")
                .arg(&script)
                .env("PATH", path)
                .output()
                .expect("run sh");
            assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
            String::from_utf8_lossy(&out.stdout).into_owned()
        };

        // Legacy util-linux 2.22 has `-P, --pairs` but NOT `-p, --paths`: must be `lsblk outdated`.
        let legacy = run_with_stub("printf ' -P, --pairs  use key=\"value\" output format\\n'");
        assert!(legacy.lines().any(|l| l == "lsblk outdated"), "stdout:\n{legacy}");

        // util-linux >= 2.23 with both `-P, --pairs` and `-p, --paths`: must be `lsblk ok`.
        let modern_pairs = run_with_stub(
            "printf ' -P, --pairs  use key=\"value\" output format\\n -p, --paths  print complete device path\\n'",
        );
        assert!(modern_pairs.lines().any(|l| l == "lsblk ok"), "stdout:\n{modern_pairs}");

        // BusyBox 1.38 stub (even if usage text contains hyphenated words): must be `lsblk busybox`.
        let busybox = run_with_stub("printf 'BusyBox v1.38.0 multi-purpose binary\\nUsage: lsblk [BLOCKDEV]...\\n'");
        assert!(busybox.lines().any(|l| l == "lsblk busybox"), "stdout:\n{busybox}");
    }

    #[test]
    fn windows_probe_checks_actual_executables_and_group_satisfaction() {
        let dir = tempfile::tempdir().expect("tempdir");
        std::fs::write(dir.path().join("iperf3.exe"), b"stub").expect("write stub");
        std::fs::write(dir.path().join("mkfs.ext4.exe"), b"stub").expect("write dotted tool");
        // Extensionless plain file and directory matching `<tool>.exe` must NOT count as executables.
        std::fs::write(dir.path().join("plain_script"), b"#!/bin/sh\n").expect("write script");
        std::fs::create_dir(dir.path().join("fake_dir.exe")).expect("mkdir");
        // `iperf3.exe.exe` must NOT match a query for `iperf3.exe` when `iperf3.exe` is missing.
        std::fs::write(dir.path().join("only_double.exe.exe"), b"stub").expect("write double ext");

        let path_env = std::env::join_paths([dir.path()]).expect("join paths");
        assert!(find_tool_in_windows_path(
            "iperf3",
            Some(path_env.as_os_str()),
            Some(".COM;.EXE;.BAT")
        ));
        // Empty / semicolon-only / bare-dot PATHEXT falls back to defaults (.com;.exe;.bat;.cmd).
        for pathext in [None, Some(""), Some(";;;"), Some(" . ; .. "), Some(".;.EXE")] {
            assert!(
                find_tool_in_windows_path("iperf3", Some(path_env.as_os_str()), pathext),
                "expected fallback match for pathext={pathext:?}"
            );
            assert!(
                !find_tool_in_windows_path("plain_script", Some(path_env.as_os_str()), pathext),
                "extensionless file must not match for pathext={pathext:?}"
            );
        }
        assert!(!find_tool_in_windows_path(
            "fake_dir",
            Some(path_env.as_os_str()),
            Some(".EXE")
        ));
        assert!(find_tool_in_windows_path(
            "mkfs.ext4",
            Some(path_env.as_os_str()),
            Some(".EXE")
        ));
        assert!(find_tool_in_windows_path(
            "iperf3.exe",
            Some(path_env.as_os_str()),
            Some(".EXE")
        ));
        assert!(!find_tool_in_windows_path(
            "only_double.exe",
            Some(path_env.as_os_str()),
            Some(".EXE")
        ));
        assert!(!find_tool_in_windows_path(
            "iperf",
            Some(path_env.as_os_str()),
            Some(".COM;.EXE;.BAT")
        ));

        let mut iperf3 = dep("iperf3", true);
        iperf3.os = vec!["windows".into()];
        iperf3.group = Some("iperf".into());
        let mut iperf2 = dep("iperf", true);
        iperf2.os = vec!["windows".into()];
        iperf2.group = Some("iperf".into());
        let mut missing_req = dep("smartctl", true);
        missing_req.os = vec!["windows".into()];

        let rep = probe_windows_report_with(
            &[iperf3, iperf2, missing_req],
            "windows",
            "Windows",
            "en",
            |t| find_tool_in_windows_path(t, Some(path_env.as_os_str()), Some(".EXE")),
        )
        .expect("probe");
        assert_eq!(rep.items[0].status, DepStatus::Installed);
        assert!(rep.items[0].group_satisfied);
        assert!(!rep.items[0].manual_only);
        assert_eq!(rep.items[1].status, DepStatus::Missing);
        assert!(rep.items[1].group_satisfied);
        assert!(rep.items[1].manual_only);
        assert_eq!(rep.items[2].status, DepStatus::Missing);
        assert!(rep.items[2].manual_only);
        // Only `smartctl` counts as missing required; `iperf` group is satisfied by `iperf3.exe`.
        assert_eq!(rep.missing_required_count, 1);
    }
}
