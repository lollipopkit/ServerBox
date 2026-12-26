//! `.fsba` archive and local development directory loading, manifest
//! validation, and package digest computation.

use std::collections::{BTreeMap, BTreeSet};
use std::io::Read;
use std::path::Path;

use flate2::read::GzDecoder;
use serde::{Deserialize, Serialize};
use tar::Archive;
use thiserror::Error;

use crate::commands::{CommandDef, validate_commands};
use crate::guards::GuardDef;
use crate::image::{
    MAX_ASSET_SUBDIR_DEPTH, MAX_PLUGIN_ASSET_BYTES, MAX_PLUGIN_ICON_BYTES, validate_asset_rel_path,
    validate_packaged_image,
};
use crate::runtime::ComponentBackend;
use crate::settings::{SettingDef, validate_settings};
use crate::sign;
use crate::watch::validate_watch;

pub const MAX_PACKAGE_BYTES: usize = 20 << 20;
const MAX_UNPACKED_BYTES: u64 = 20 << 20;
const HEADER_ALLOWANCE: u64 = 4 << 20;
const MAX_FILES: usize = 2000;
const MAX_PATH_BYTES: usize = 200;
const MAX_MANIFEST_BYTES: usize = 64 << 10;

/// Allowlisted permissions matching Monitor's `.fsba` API 2 contract.
pub const KNOWN_PERMISSIONS: &[&str] = &[
    "notifications",
    "background",
    "status",
    "process",
    "exec-argv",
    "root",
    "providers",
    "network",
    "metrics",
    "events",
    "guard",
];

const MAX_EXEC_ALLOW_ENTRIES: usize = 64;
const MAX_EXEC_PROGRAM_BYTES: usize = 128;
const FORBIDDEN_EXEC_BASENAMES: &[&str] = &[
    "sh", "bash", "dash", "zsh", "ash", "ksh", "mksh", "csh", "tcsh", "fish", "nu", "nushell",
    "env", "eval", "exec", "xargs", "busybox", "toybox", "coreutils", "nice", "nohup", "timeout",
    "stdbuf", "setsid", "strace", "expect", "socat", "script", "watch", "command", "rsh", "time",
    "su", "sudo", "doas", "pkexec", "ssh", "chroot", "nsenter", "unshare", "python", "python3",
    "perl", "ruby", "node", "deno", "bun", "lua", "php", "tclsh", "awk", "gawk", "mawk", "sed",
    "find", "osascript", "wscript", "cscript", "mshta", "rundll32", "regsvr32", "cmd", "powershell",
    "pwsh",
];

const FORBIDDEN_EXEC_EXTENSIONS: &[&str] = &[
    ".cmd", ".bat", ".ps1", ".vbs", ".com", ".scr", ".pif", ".sh", ".bash", ".zsh", ".ksh", ".ash",
    ".dash", ".csh", ".tcsh", ".fish", ".py", ".pl", ".rb", ".js", ".mjs",
];

fn exec_program_basename(program: &str) -> &str {
    let base = program.rsplit(['/', '\\']).next().unwrap_or(program);
    base.strip_suffix(".exe").or_else(|| base.strip_suffix(".EXE")).unwrap_or(base)
}

fn is_forbidden_exec_name(lower_base: &str) -> bool {
    if FORBIDDEN_EXEC_EXTENSIONS.iter().any(|ext| lower_base.ends_with(ext)) {
        return true;
    }
    if FORBIDDEN_EXEC_BASENAMES.contains(&lower_base) {
        return true;
    }
    // Reject versioned or packaged variants like `bash5`, `zsh-5.9`,
    // `python3.12`, `python_3.12`, `busybox-static`, `busybox_static`, or `sh.distrib`.
    let head = lower_base
        .split(['-', '_', '.'])
        .next()
        .unwrap_or(lower_base);
    let stem = head.trim_end_matches(|c: char| c.is_ascii_digit());
    FORBIDDEN_EXEC_BASENAMES.contains(&head) || FORBIDDEN_EXEC_BASENAMES.contains(&stem)
}

/// Validates a single executable entry for `manifest.execAllow` or `sbm:app/argv::exec`.
///
/// NOTE: `exec-argv` avoids shell-metacharacter injection and declares command
/// dependencies up front; it is not a full sandbox against arbitrary code
/// execution if a plugin holds `process` or an unsafe binary is allowlisted.
pub fn validate_exec_program(program: &str) -> Result<(), String> {
    if program.is_empty() || program.len() > MAX_EXEC_PROGRAM_BYTES {
        return Err("invalid execAllow entry length".into());
    }
    if program.starts_with('-') {
        return Err("execAllow entry must not start with `-`".into());
    }
    if program.bytes().any(|b| b <= 0x20 || b == 0x7f) {
        return Err("execAllow entry contains whitespace or control character".into());
    }
    if program.contains("..") {
        return Err("execAllow entry must not contain `..`".into());
    }
    if program.contains('\\') || program.contains(':') || program.contains("//") {
        return Err("execAllow entry must not contain `\\`, `:`, or `//` (UNC/drive paths are forbidden)".into());
    }
    if program.contains('/') && !program.starts_with('/') {
        return Err("execAllow relative paths with `/` are forbidden".into());
    }
    let base = exec_program_basename(program).to_ascii_lowercase();
    if base.is_empty() || is_forbidden_exec_name(&base) {
        return Err(format!("shell, interpreter, or proxy executable `{program}` is forbidden in execAllow"));
    }
    Ok(())
}

/// Validates the optional `execAllow` allowlist declared in `manifest.json`.
pub fn validate_exec_allow(allow: &[String]) -> Result<(), String> {
    if allow.len() > MAX_EXEC_ALLOW_ENTRIES {
        return Err("too many execAllow entries".into());
    }
    let mut seen = BTreeSet::new();
    for entry in allow {
        validate_exec_program(entry)?;
        if !seen.insert(entry.as_str()) {
            return Err(format!("duplicate execAllow entry `{entry}`"));
        }
    }
    Ok(())
}

/// Validates one `sbm:app/argv::exec` invocation against [allow].
pub fn validate_exec_invocation(argv: &[String], allow: &[String]) -> Result<(), String> {
    let Some(program) = argv.first() else {
        return Err("argv must not be empty".into());
    };
    validate_exec_program(program)?;
    if argv.iter().any(|arg| arg.contains('\0')) {
        return Err("argv entry contains NUL byte".into());
    }
    if !allow.iter().any(|entry| entry == program) {
        return Err(format!("executable `{program}` is not in manifest execAllow"));
    }
    Ok(())
}

/// Allowlisted host card slots a plugin's `ui.card` can blend into.
///
/// `"card"` (or omitted) renders a standalone server-detail card; the named
/// host slots (`compute`, `storage`, `network`, `hardware`, `system`) embed the
/// plugin directly inside the corresponding native detail card.
pub const KNOWN_CARD_SLOTS: &[&str] = &[
    "card",
    "compute",
    "storage",
    "network",
    "hardware",
    "system",
];

/// Allowlisted host runtimes a `.fsba` package may target.
pub const KNOWN_HOSTS: &[&str] = &["app", "monitor"];

/// Validates an optional `hosts` allowlist (empty preserves backward
/// compatibility for manifests that predate the field).
pub fn validate_hosts(hosts: &[String]) -> Result<(), String> {
    if hosts.len() > KNOWN_HOSTS.len() {
        return Err("invalid hosts".into());
    }
    let mut seen = BTreeSet::new();
    for host in hosts {
        if !KNOWN_HOSTS.contains(&host.as_str()) {
            return Err(format!("unknown host `{host}`"));
        }
        if !seen.insert(host.as_str()) {
            return Err(format!("duplicate host `{host}`"));
        }
    }
    Ok(())
}

/// Returns whether a package declaring `hosts` and `kind` may run on `host`.
///
/// Empty/omitted `hosts` falls back to backward-compatible inference:
/// `"monitor"` accepts legacy `web` and `wasm` packages, while `"app"` accepts
/// legacy `wasm` packages.
pub fn supports_host(hosts: &[String], kind: &str, host: &str) -> bool {
    if !hosts.is_empty() {
        return hosts.iter().any(|h| h == host);
    }
    match host {
        "monitor" => true,
        "app" => kind == "wasm",
        _ => false,
    }
}

/// A host's release as `major.minor.patch`: what `minHostVersion` and
/// `maxHostVersion` are compared with. The App and Monitor number theirs
/// apart, so a version means nothing without its host.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub struct HostVersion([u32; 3]);

impl HostVersion {
    /// [text] as three plain numbers.
    fn parse_exact(text: &str) -> Option<Self> {
        let mut parts = text.split('.');
        let mut out = [0u32; 3];
        for slot in &mut out {
            let part = parts.next()?;
            if part.is_empty() || part.len() > 9 || !part.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            *slot = part.parse().ok()?;
        }
        parts.next().is_none().then_some(Self(out))
    }

    /// A host's own version: `0.7.0-beta.1` counts as the `0.7.0` it leads to,
    /// having the contract a package asks for.
    pub fn of_host(text: &str) -> Option<Self> {
        Self::parse_exact(text.trim().split(['-', '+']).next()?)
    }
}

impl std::fmt::Display for HostVersion {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let [major, minor, patch] = self.0;
        write!(f, "{major}.{minor}.{patch}")
    }
}

/// The host a package is about to run on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Host {
    /// One of [`KNOWN_HOSTS`].
    pub name: &'static str,
    pub version: HostVersion,
}

/// Validates `minHostVersion` and `maxHostVersion`: known hosts, plain
/// `major.minor.patch` versions, and a range that is not empty.
pub fn validate_host_versions(
    min: &BTreeMap<String, String>,
    max: &BTreeMap<String, String>,
) -> Result<(), String> {
    for (field, versions) in [("minHostVersion", min), ("maxHostVersion", max)] {
        for (host, version) in versions {
            if !KNOWN_HOSTS.contains(&host.as_str()) {
                return Err(format!("{field}: unknown host `{host}`"));
            }
            if HostVersion::parse_exact(version).is_none() {
                return Err(format!("{field}: `{version}` is not major.minor.patch"));
            }
        }
    }
    for (host, low) in min {
        let high = max.get(host).and_then(|v| HostVersion::parse_exact(v));
        if high.is_some_and(|high| HostVersion::parse_exact(low) > Some(high)) {
            return Err(format!("minHostVersion is above maxHostVersion for `{host}`"));
        }
    }
    Ok(())
}

/// [`Manifest::check_host_version`] for a catalog entry's own copy of the range.
pub fn check_host_version(
    min: &BTreeMap<String, String>,
    max: &BTreeMap<String, String>,
    host: Host,
) -> Result<(), PackageError> {
    let bound = |versions: &BTreeMap<String, String>| {
        versions.get(host.name).and_then(|v| HostVersion::parse_exact(v))
    };
    let (min, max) = (bound(min), bound(max));
    if min.is_some_and(|min| host.version < min) || max.is_some_and(|max| host.version > max) {
        return Err(PackageError::HostVersion { host, min, max });
    }
    Ok(())
}

/// Desk window size dimensions declared in Monitor `manifest.json`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ManifestSize {
    pub width: u32,
    pub height: u32,
}

/// File/directory opener declarations for Monitor Desk apps.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ManifestOpens {
    #[serde(default)]
    pub dirs: bool,
    #[serde(default)]
    pub ext: Vec<String>,
}

/// Unified `.fsba` package manifest shared by ServerBox App and Monitor.
///
/// Unknown optional fields are intentionally ignored at runtime so older hosts
/// remain forward-compatible with manifests written for newer releases.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Manifest {
    pub publisher: String,
    pub name: String,
    pub version: String,
    pub api: u32,
    pub kind: String,
    pub title: serde_json::Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<serde_json::Value>,
    #[serde(default)]
    pub glyph: String,
    #[serde(default)]
    pub tone: String,
    /// Optional relative path to a packaged icon image (`assets/icon.png`,
    /// `.webp`, `.jpg`, `.gif`, `.svg`), covered by the ML-DSA-87 signature.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
    #[serde(default)]
    pub permissions: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub instances: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub size: Option<ManifestSize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub min_size: Option<ManifestSize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub opens: Option<ManifestOpens>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub keywords: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub os: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub hosts: Vec<String>,
    /// The oldest and newest release of each host (`app`, `monitor`) the package
    /// runs on, both included. A host with no entry is not limited.
    #[serde(default, rename = "minHostVersion", skip_serializing_if = "BTreeMap::is_empty")]
    pub min_host_version: BTreeMap<String, String>,
    #[serde(default, rename = "maxHostVersion", skip_serializing_if = "BTreeMap::is_empty")]
    pub max_host_version: BTreeMap<String, String>,
    #[serde(default, rename = "cardSlot", skip_serializing_if = "Option::is_none")]
    pub card_slot: Option<String>,
    /// Allowlisted executables for `sbm:app/argv::exec` (`exec-argv` permission).
    #[serde(default, rename = "execAllow", skip_serializing_if = "Vec::is_empty")]
    pub exec_allow: Vec<String>,
    /// Optional outbound HTTP host/network allowlist for `network` permission
    /// (entries: `"public"`, `"loopback"`, `"private"`, exact host/IP, or `*.domain.tld`,
    /// optionally with `:port`).
    #[serde(default, rename = "httpAllow", skip_serializing_if = "Vec::is_empty")]
    pub http_allow: Vec<String>,
    /// What the user may set, drawn and kept by the host (`sbm:app/settings`).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub settings: Vec<SettingDef>,
    /// What the host offers to run where it applies (`sbm:app/commands`).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub commands: Vec<CommandDef>,
    /// The metrics it is told of when they change (`hook-event.metrics-changed`).
    #[serde(default, rename = "watchMetrics", skip_serializing_if = "Vec::is_empty")]
    pub watch_metrics: Vec<String>,
    /// What it is asked about before the host does it (`sbm:app/guards`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub guards: Option<GuardDef>,
}

impl Manifest {
    pub fn id(&self) -> String {
        format!("{}.{}", self.publisher, self.name)
    }

    pub fn supports_host(&self, host: &str) -> bool {
        supports_host(&self.hosts, &self.kind, host)
    }

    /// Refuses a [host] older or newer than the package runs on. Asked before a
    /// package is installed or updated; one already installed goes on running.
    pub fn check_host_version(&self, host: Host) -> Result<(), PackageError> {
        check_host_version(&self.min_host_version, &self.max_host_version, host)
    }

    /// Whether the manifest targets a machine matching any entry in [systems]
    /// (matching `darwin` and `macos` interchangeably).
    pub fn for_os(&self, systems: &[String]) -> bool {
        self.os.is_empty()
            || self.os.iter().any(|o| {
                systems.contains(o)
                    || (o == "darwin" && systems.iter().any(|s| s == "macos"))
                    || (o == "macos" && systems.iter().any(|s| s == "darwin"))
            })
    }

    /// Whether [backend] answers for what the manifest declares of it.
    pub fn check_exports(&self, backend: &ComponentBackend) -> Result<(), String> {
        for (declared, exported, what) in [
            (!self.commands.is_empty(), backend.has_commands(), "commands"),
            (self.guards.is_some(), backend.has_guards(), "guards"),
        ] {
            if declared && !exported {
                return Err(format!("{what} are declared and `sbm:app/{what}` is not exported"));
            }
        }
        Ok(())
    }

    pub fn title_for(&self, locale: &str) -> String {
        localized_text(&self.title, locale).unwrap_or_else(|| self.id())
    }

    pub fn description_for(&self, locale: &str) -> Option<String> {
        self.description.as_ref().and_then(|v| localized_text(v, locale))
    }

    pub fn validate(&self, first_party_signer: Option<&str>) -> Result<(), PackageError> {
        if !valid_segment(&self.publisher, 2, 24) || !valid_segment(&self.name, 1, 24) {
            return Err(PackageError::InvalidManifest("invalid publisher or name".into()));
        }
        if self.publisher == "serverbox" && first_party_signer.is_none() {
            return Err(PackageError::ReservedPublisher);
        }
        if self.version.trim().is_empty()
            || self.version.len() > 64
            || self.version.chars().any(char::is_control)
        {
            return Err(PackageError::InvalidManifest("invalid version".into()));
        }
        if self.kind != "wasm" {
            return Err(PackageError::UnsupportedKind(self.kind.clone()));
        }
        if self.api != 2 {
            return Err(PackageError::UnsupportedApi(self.api));
        }
        if !valid_localized(&self.title, 64) {
            return Err(PackageError::InvalidManifest("invalid title".into()));
        }
        if self.description.as_ref().is_some_and(|d| !valid_localized(d, 600)) {
            return Err(PackageError::InvalidManifest("invalid description".into()));
        }
        if !self.glyph.is_empty()
            && (self.glyph.len() > 64
                || !self
                    .glyph
                    .bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_'))
        {
            return Err(PackageError::InvalidManifest("invalid glyph".into()));
        }
        if !self.tone.is_empty()
            && (self.tone.len() > 32
                || !self
                    .tone
                    .bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_'))
        {
            return Err(PackageError::InvalidManifest("invalid tone".into()));
        }
        if self.keywords.len() > 16 || !self.keywords.iter().all(|k| short_text(k, 32)) {
            return Err(PackageError::InvalidManifest("invalid keywords".into()));
        }
        if self.os.len() > 16
            || !self.os.iter().all(|o| {
                (1..=32).contains(&o.len())
                    && o.bytes()
                        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b"._-".contains(&b))
            })
        {
            return Err(PackageError::InvalidManifest("invalid os".into()));
        }
        if let Some(icon) = self.icon.as_deref() {
            validate_asset_rel_path(icon)
                .map_err(|e| PackageError::InvalidManifest(format!("invalid icon: {e}")))?;
        }
        if let Some(slot) = self.card_slot.as_deref()
            && !KNOWN_CARD_SLOTS.contains(&slot)
        {
            return Err(PackageError::InvalidManifest("invalid cardSlot".into()));
        }
        validate_hosts(&self.hosts).map_err(PackageError::InvalidManifest)?;
        validate_host_versions(&self.min_host_version, &self.max_host_version)
            .map_err(PackageError::InvalidManifest)?;
        validate_exec_allow(&self.exec_allow).map_err(PackageError::InvalidManifest)?;
        crate::net::validate_http_allow(&self.http_allow).map_err(PackageError::InvalidManifest)?;
        validate_settings(&self.settings).map_err(PackageError::InvalidManifest)?;
        validate_commands(&self.commands).map_err(PackageError::InvalidManifest)?;
        validate_watch(&self.watch_metrics, &self.permissions).map_err(PackageError::InvalidManifest)?;
        if let Some(guards) = &self.guards {
            guards.validate(&self.permissions).map_err(PackageError::InvalidManifest)?;
        }
        if !self.supports_host("app") {
            return Err(PackageError::UnsupportedHost("app"));
        }
        let mut seen = BTreeSet::new();
        for perm in &self.permissions {
            if !KNOWN_PERMISSIONS.contains(&perm.as_str()) {
                return Err(PackageError::InvalidManifest(format!("unknown permission `{perm}`")));
            }
            if !seen.insert(perm.as_str()) {
                return Err(PackageError::InvalidManifest(format!("duplicate permission `{perm}`")));
            }
        }
        Ok(())
    }
}

fn short_text(text: &str, max: usize) -> bool {
    (1..=max).contains(&text.chars().count()) && !text.chars().any(char::is_control)
}

pub(crate) fn valid_localized(text: &serde_json::Value, max: usize) -> bool {
    match text {
        serde_json::Value::String(t) => short_text(t, max),
        serde_json::Value::Object(map) => {
            !map.is_empty()
                && map.len() <= 32
                && map
                    .iter()
                    .all(|(loc, t)| short_text(loc, 16) && t.as_str().is_some_and(|s| short_text(s, max)))
        }
        _ => false,
    }
}

fn valid_segment(s: &str, min_len: usize, max_len: usize) -> bool {
    let bytes = s.as_bytes();
    if bytes.len() < min_len || bytes.len() > max_len {
        return false;
    }
    if !bytes[0].is_ascii_lowercase() {
        return false;
    }
    bytes.iter().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || *b == b'_')
}

pub fn localized_text(v: &serde_json::Value, locale: &str) -> Option<String> {
    if let Some(s) = v.as_str() {
        return (!s.is_empty()).then(|| s.to_string());
    }
    let obj = v.as_object()?;
    fn non_empty(v: &serde_json::Value) -> Option<&str> {
        v.as_str().filter(|s| !s.is_empty())
    }
    let norm = locale.trim().replace('_', "-").to_ascii_lowercase();
    if !norm.is_empty() {
        if let Some(s) = obj
            .iter()
            .find(|(k, _)| k.replace('_', "-").to_ascii_lowercase() == norm)
            .and_then(|(_, v)| non_empty(v))
        {
            return Some(s.to_string());
        }
        // Map Simplified/Traditional Chinese regional and script tags cleanly
        // so manifests using either `zh` or `zh-CN` resolve across all hosts.
        if (norm == "zh-hk" || norm == "zh-mo" || norm.starts_with("zh-hant"))
            && let Some(s) = obj
                .iter()
                .find(|(k, _)| k.replace('_', "-").eq_ignore_ascii_case("zh-tw"))
                .and_then(|(_, v)| non_empty(v))
        {
            return Some(s.to_string());
        }
        if (norm == "zh" || norm == "zh-cn" || norm == "zh-sg" || norm == "zh-my" || norm.starts_with("zh-hans"))
            && let Some(s) = ["zh", "zh-cn"].iter().find_map(|target| {
                obj.iter()
                    .find(|(k, _)| k.replace('_', "-").eq_ignore_ascii_case(target))
                    .and_then(|(_, v)| non_empty(v))
            })
        {
            return Some(s.to_string());
        }
        if let Some((lang, _)) = norm.split_once('-')
            && let Some(s) = obj
                .iter()
                .find(|(k, _)| k.eq_ignore_ascii_case(lang))
                .and_then(|(_, v)| non_empty(v))
        {
            return Some(s.to_string());
        }
    }
    obj.get("en")
        .and_then(non_empty)
        .or_else(|| obj.values().find_map(non_empty))
        .map(str::to_string)
}

#[derive(Debug, Error)]
pub enum PackageError {
    #[error("package exceeds size limit")]
    TooLarge,
    #[error("invalid archive: {0}")]
    InvalidArchive(String),
    #[error("unsafe entry path: {0}")]
    UnsafePath(String),
    #[error("duplicate archive entry: {0}")]
    DuplicateEntry(String),
    #[error("missing required file: {0}")]
    MissingFile(&'static str),
    #[error("invalid manifest: {0}")]
    InvalidManifest(String),
    #[error("unsupported package kind: {0}")]
    UnsupportedKind(String),
    #[error("package does not support host `{0}`")]
    UnsupportedHost(&'static str),
    #[error("package does not run on {} {}", host.name, host.version)]
    HostVersion {
        host: Host,
        min: Option<HostVersion>,
        max: Option<HostVersion>,
    },
    #[error("unsupported API version: {0}")]
    UnsupportedApi(u32),
    #[error("bad package signature")]
    BadSignature,
    #[error("reserved publisher `serverbox` requires first-party signature")]
    ReservedPublisher,
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
}

/// Unpacked and validated plugin package ready for compilation.
#[derive(Debug, Clone)]
pub struct LoadedPackage {
    pub manifest: Manifest,
    pub wasm_bytes: Vec<u8>,
    /// BLAKE3 hex digest of `wasm_bytes`, used for cache addressing.
    pub wasm_digest: String,
    /// Combined BLAKE3 hex digest of `manifest.json` + `backend.wasm`, used for
    /// dev-directory hot-reload change detection.
    pub content_digest: String,
    /// Verified first-party ML-DSA-87 signing key id, if present.
    pub signer: Option<String>,
    /// Fingerprint of the publisher's own key, when it signed the package
    /// (`sign::Signer::Publisher`).
    pub publisher_key: Option<String>,
    /// Whether the package also ships a static web bundle (`ui/index.html`).
    pub has_web_ui: bool,
    /// Validated packaged icon bytes (from `manifest.icon`), if declared.
    pub icon_bytes: Option<Vec<u8>>,
    /// Canonical MIME type of `icon_bytes` (`image/png`, `image/svg+xml`, etc.).
    pub icon_mime: Option<String>,
}

fn combined_digest(
    manifest_raw: &[u8],
    wasm_bytes: &[u8],
    icon_bytes: Option<&[u8]>,
    assets_digest: Option<&[u8; 32]>,
) -> String {
    let mut hasher = blake3::Hasher::new();
    hasher.update(&(manifest_raw.len() as u64).to_le_bytes());
    hasher.update(manifest_raw);
    hasher.update(&(wasm_bytes.len() as u64).to_le_bytes());
    hasher.update(wasm_bytes);
    if let Some(icon) = icon_bytes {
        hasher.update(&(icon.len() as u64).to_le_bytes());
        hasher.update(icon);
    }
    if let Some(ad) = assets_digest {
        hasher.update(b"assets:");
        hasher.update(ad);
    }
    hasher.finalize().to_hex().to_string()
}

fn hash_fsba_assets(files: &BTreeMap<String, Vec<u8>>) -> Option<[u8; 32]> {
    let mut hasher = blake3::Hasher::new();
    let mut any = false;
    for (path, data) in files {
        if path.starts_with("assets/") {
            any = true;
            hasher.update(&(path.len() as u64).to_le_bytes());
            hasher.update(path.as_bytes());
            hasher.update(&(data.len() as u64).to_le_bytes());
            hasher.update(data);
        }
    }
    any.then(|| *hasher.finalize().as_bytes())
}

const MAX_DEV_ASSET_FILES: usize = 256;
const MAX_DEV_ASSET_SCAN_ENTRIES: usize = 512;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct DevAssetStat {
    size: u64,
    mtime_sec: i64,
    mtime_nsec: i64,
}

#[cfg(unix)]
fn collect_dev_asset_entries_fd(
    dir_fd: std::os::fd::OwnedFd,
    prefix: &str,
    depth: usize,
    scanned: &mut usize,
    out: &mut BTreeMap<String, DevAssetStat>,
) -> Result<(), PackageError> {
    use std::ffi::{CStr, CString};
    use std::os::fd::{FromRawFd, IntoRawFd, OwnedFd};

    if depth > MAX_ASSET_SUBDIR_DEPTH {
        return Err(PackageError::TooLarge);
    }
    let raw_fd = dir_fd.into_raw_fd();
    // SAFETY: `raw_fd` is a valid owned directory fd; `fdopendir` takes ownership on success.
    let dirp = unsafe { libc::fdopendir(raw_fd) };
    if dirp.is_null() {
        // SAFETY: `fdopendir` failed, so we still own `raw_fd` and must close it.
        unsafe { libc::close(raw_fd) };
        return Err(PackageError::Io(std::io::Error::last_os_error()));
    }
    struct DirGuard(*mut libc::DIR);
    impl Drop for DirGuard {
        fn drop(&mut self) {
            // SAFETY: `self.0` is a live `DIR*` returned by `fdopendir`.
            unsafe { libc::closedir(self.0) };
        }
    }
    let guard = DirGuard(dirp);
    // SAFETY: `guard.0` is an open `DIR*`.
    let dfd = unsafe { libc::dirfd(guard.0) };
    if dfd < 0 {
        return Err(PackageError::Io(std::io::Error::last_os_error()));
    }

    let mut names = Vec::new();
    loop {
        // SAFETY: `guard.0` is exclusively accessed on this thread.
        let ent = unsafe { libc::readdir(guard.0) };
        if ent.is_null() {
            break;
        }
        // SAFETY: `d_name` is a NUL-terminated C string within `dirent`.
        let name_c = unsafe { CStr::from_ptr((*ent).d_name.as_ptr()) };
        let Ok(name_str) = name_c.to_str() else {
            continue;
        };
        if name_str.starts_with('.') {
            continue;
        }
        *scanned += 1;
        if *scanned > MAX_DEV_ASSET_SCAN_ENTRIES {
            return Err(PackageError::TooLarge);
        }
        names.push(name_str.to_string());
    }
    names.sort();

    for name_str in names {
        let Ok(name_c) = CString::new(name_str.as_str()) else {
            continue;
        };
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        // SAFETY: `dfd` is a valid directory fd, `name_c` is NUL-terminated, `st` is valid.
        if unsafe { libc::fstatat(dfd, name_c.as_ptr(), &mut st, libc::AT_SYMLINK_NOFOLLOW) } != 0 {
            continue;
        }
        // 32-bit Android gives `st_mode` wider than `mode_t`.
        let ftype = st.st_mode as libc::mode_t & libc::S_IFMT;
        if ftype == libc::S_IFLNK {
            continue;
        }
        let rel = if prefix.is_empty() {
            format!("assets/{name_str}")
        } else {
            format!("{prefix}/{name_str}")
        };
        if ftype == libc::S_IFDIR {
            if depth >= MAX_ASSET_SUBDIR_DEPTH {
                return Err(PackageError::TooLarge);
            }
            // SAFETY: `dfd` is valid, `name_c` is NUL-terminated; O_NOFOLLOW blocks symlink races.
            let child_fd = unsafe {
                libc::openat(
                    dfd,
                    name_c.as_ptr(),
                    libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                )
            };
            if child_fd >= 0 {
                // SAFETY: `child_fd` is a valid freshly opened directory fd.
                let owned = unsafe { OwnedFd::from_raw_fd(child_fd) };
                collect_dev_asset_entries_fd(owned, &rel, depth + 1, scanned, out)?;
            }
        } else if ftype == libc::S_IFREG {
            if out.len() >= MAX_DEV_ASSET_FILES {
                return Err(PackageError::TooLarge);
            }
            out.insert(
                rel,
                DevAssetStat {
                    size: st.st_size.max(0) as u64,
                    mtime_sec: st.st_mtime as i64,
                    mtime_nsec: st.st_mtime_nsec as i64,
                },
            );
        }
    }
    drop(guard);
    Ok(())
}

#[cfg(unix)]
fn collect_dev_assets(dir: &Path) -> Result<BTreeMap<String, DevAssetStat>, PackageError> {
    use std::ffi::CString;
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};

    let mut out = BTreeMap::new();
    let Ok(root_c) = CString::new(dir.as_os_str().as_encoded_bytes()) else {
        return Ok(out);
    };
    // SAFETY: `root_c` is NUL-terminated.
    let raw_root = unsafe {
        libc::open(
            root_c.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC,
        )
    };
    if raw_root < 0 {
        return Ok(out);
    }
    // SAFETY: `raw_root` is a freshly opened directory fd.
    let root_fd = unsafe { OwnedFd::from_raw_fd(raw_root) };
    let assets_c = CString::new("assets").unwrap();
    // SAFETY: `root_fd` is valid; O_NOFOLLOW ensures `assets` is not a symlink.
    let raw_assets = unsafe {
        libc::openat(
            root_fd.as_raw_fd(),
            assets_c.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
        )
    };
    if raw_assets < 0 {
        return Ok(out);
    }
    // SAFETY: `raw_assets` is a freshly opened directory fd.
    let assets_fd = unsafe { OwnedFd::from_raw_fd(raw_assets) };
    let mut scanned = 0usize;
    collect_dev_asset_entries_fd(assets_fd, "", 0, &mut scanned, &mut out)?;
    Ok(out)
}

#[cfg(not(unix))]
fn collect_dev_asset_entries(
    dir: &Path,
    prefix: &str,
    depth: usize,
    scanned: &mut usize,
    out: &mut BTreeMap<String, DevAssetStat>,
) -> Result<(), PackageError> {
    if depth > MAX_ASSET_SUBDIR_DEPTH {
        return Err(PackageError::TooLarge);
    }
    let Ok(rd) = std::fs::read_dir(dir) else {
        return Ok(());
    };
    let mut entries = Vec::new();
    for entry in rd.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if name_str.starts_with('.') {
            continue;
        }
        *scanned += 1;
        if *scanned > MAX_DEV_ASSET_SCAN_ENTRIES {
            return Err(PackageError::TooLarge);
        }
        entries.push((name_str.to_string(), entry.path()));
    }
    entries.sort_by(|a, b| a.0.cmp(&b.0));
    for (name_str, path) in entries {
        let Ok(meta) = std::fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() {
            continue;
        }
        let rel = if prefix.is_empty() {
            format!("assets/{name_str}")
        } else {
            format!("{prefix}/{name_str}")
        };
        if meta.is_dir() {
            if depth >= MAX_ASSET_SUBDIR_DEPTH {
                return Err(PackageError::TooLarge);
            }
            collect_dev_asset_entries(&path, &rel, depth + 1, scanned, out)?;
        } else if meta.is_file() {
            if out.len() >= MAX_DEV_ASSET_FILES {
                return Err(PackageError::TooLarge);
            }
            let (mtime_sec, mtime_nsec) = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|d| (d.as_secs() as i64, d.subsec_nanos() as i64))
                .unwrap_or((0, 0));
            out.insert(
                rel,
                DevAssetStat {
                    size: meta.len(),
                    mtime_sec,
                    mtime_nsec,
                },
            );
        }
    }
    Ok(())
}

#[cfg(not(unix))]
fn collect_dev_assets(dir: &Path) -> Result<BTreeMap<String, DevAssetStat>, PackageError> {
    let mut out = BTreeMap::new();
    let assets_dir = dir.join("assets");
    if let Ok(meta) = std::fs::symlink_metadata(&assets_dir)
        && !meta.file_type().is_symlink()
        && meta.is_dir()
    {
        let mut scanned = 0usize;
        collect_dev_asset_entries(&assets_dir, "", 0, &mut scanned, &mut out)?;
    }
    Ok(out)
}

fn open_dev_asset_confined(dir: &Path, norm: &str) -> Result<std::fs::File, PackageError> {
    #[cfg(unix)]
    {
        open_confined_file(dir, norm)
    }
    #[cfg(not(unix))]
    {
        let mut cur = dir.to_path_buf();
        let segments: Vec<&str> = norm.split('/').collect();
        for seg in &segments[..segments.len().saturating_sub(1)] {
            cur.push(seg);
            let meta = std::fs::symlink_metadata(&cur)?;
            if meta.file_type().is_symlink() || !meta.is_dir() {
                return Err(PackageError::UnsafePath(norm.to_string()));
            }
        }
        cur.push(segments[segments.len() - 1]);
        open_no_symlink(&cur)
    }
}

fn hash_dev_assets(dir: &Path) -> Result<Option<[u8; 32]>, PackageError> {
    let entries = collect_dev_assets(dir)?;
    if entries.is_empty() {
        return Ok(None);
    }
    let mut hasher = blake3::Hasher::new();
    for (rel, stat) in entries {
        hasher.update(&(rel.len() as u64).to_le_bytes());
        hasher.update(rel.as_bytes());
        if let Ok(norm) = validate_asset_rel_path(&rel)
            && let Ok(file) = open_dev_asset_confined(dir, &norm)
            && let Ok(bytes) = read_file_bounded(file, MAX_PLUGIN_ASSET_BYTES)
        {
            hasher.update(&(bytes.len() as u64).to_le_bytes());
            hasher.update(&bytes);
            continue;
        }
        hasher.update(&stat.size.to_le_bytes());
    }
    Ok(Some(*hasher.finalize().as_bytes()))
}

/// Computes a lightweight metadata fingerprint covering `manifest.json`,
/// `backend.wasm`, and all regular files under `assets/` (never following
/// symlinks) so `spawn_dev_watcher` detects edits to icons and UI assets alike.
pub(crate) fn fingerprint_dev_dir(dir: &Path) -> [u8; 32] {
    let mut hasher = blake3::Hasher::new();
    for name in ["manifest.json", "backend.wasm"] {
        hasher.update(name.as_bytes());
        hasher.update(b"\0");
        if let Ok(meta) = std::fs::symlink_metadata(dir.join(name))
            && !meta.file_type().is_symlink()
            && meta.is_file()
        {
            hasher.update(&meta.len().to_le_bytes());
            if let Ok(mtime) = meta.modified()
                && let Ok(dur) = mtime.duration_since(std::time::UNIX_EPOCH)
            {
                hasher.update(&dur.as_nanos().to_le_bytes());
            }
        }
    }
    match collect_dev_assets(dir) {
        Ok(entries) => {
            for (rel, stat) in entries {
                hasher.update(rel.as_bytes());
                hasher.update(b"\0");
                hasher.update(&stat.size.to_le_bytes());
                hasher.update(&stat.mtime_sec.to_le_bytes());
                hasher.update(&stat.mtime_nsec.to_le_bytes());
            }
        }
        Err(_) => {
            // Distinct sentinel so crossing the asset-count/depth ceiling triggers a reload
            // and surfaces the validation error instead of silently keeping stale state.
            hasher.update(b"\0!assets_limit_exceeded");
        }
    }
    *hasher.finalize().as_bytes()
}

/// Extracts and validates the regular file map from a `.fsba` (gzipped tar)
/// archive, enforcing archive/entry size caps, path safety, and uniqueness.
pub fn unpack_fsba_files(bytes: &[u8]) -> Result<BTreeMap<String, Vec<u8>>, PackageError> {
    if bytes.len() > MAX_PACKAGE_BYTES {
        return Err(PackageError::TooLarge);
    }
    // Bound the decompressed stream BEFORE tar parses PAX/GNU headers so a
    // compressed tar header bomb cannot OOM the process.
    let stream_limit = MAX_UNPACKED_BYTES + HEADER_ALLOWANCE;
    let decoder = GzDecoder::new(bytes).take(stream_limit + 1);
    let mut archive = Archive::new(decoder);
    let mut files = BTreeMap::new();
    let mut total_unpacked: u64 = 0;
    let mut entries_seen: usize = 0;

    let entries = archive.entries().map_err(|e| PackageError::InvalidArchive(e.to_string()))?;
    for entry in entries {
        let mut entry = entry.map_err(|e| PackageError::InvalidArchive(e.to_string()))?;
        entries_seen += 1;
        if entries_seen > MAX_FILES {
            return Err(PackageError::TooLarge);
        }
        let etype = entry.header().entry_type();
        if etype.is_dir() {
            continue;
        }
        if !etype.is_file() {
            return Err(PackageError::InvalidArchive("non-regular entry".into()));
        }
        let raw_path = entry.path().map_err(|e| PackageError::InvalidArchive(e.to_string()))?;
        let norm = normalize_entry_path(&raw_path)?;
        if files.contains_key(&norm) {
            return Err(PackageError::DuplicateEntry(norm));
        }
        let size = entry.size();
        total_unpacked = total_unpacked.saturating_add(size);
        if total_unpacked > MAX_UNPACKED_BYTES {
            return Err(PackageError::TooLarge);
        }
        let mut buf = Vec::with_capacity(size.min(1 << 20) as usize);
        entry
            .by_ref()
            .take(size.saturating_add(1))
            .read_to_end(&mut buf)
            .map_err(|e| PackageError::InvalidArchive(e.to_string()))?;
        if buf.len() as u64 != size {
            return Err(PackageError::TooLarge);
        }
        files.insert(norm, buf);
    }
    if archive.into_inner().limit() == 0 {
        return Err(PackageError::TooLarge);
    }
    Ok(files)
}

/// Reads and validates a `.fsba` (gzipped tar) package from raw bytes.
pub fn load_fsba(bytes: &[u8]) -> Result<LoadedPackage, PackageError> {
    let mut files = unpack_fsba_files(bytes)?;

    let (signer_id, publisher_key) = signed_by(&files)?;
    let manifest_raw = files.get("manifest.json").ok_or(PackageError::MissingFile("manifest.json"))?.clone();
    if manifest_raw.len() > MAX_MANIFEST_BYTES {
        return Err(PackageError::InvalidManifest("manifest too large".into()));
    }
    let manifest: Manifest =
        serde_json::from_slice(&manifest_raw).map_err(|e| PackageError::InvalidManifest(e.to_string()))?;
    manifest.validate(signer_id)?;

    let wasm_bytes = files.remove("backend.wasm").ok_or(PackageError::MissingFile("backend.wasm"))?;
    let (icon_bytes, icon_mime) = if let Some(icon_raw) = manifest.icon.as_deref() {
        let norm = validate_asset_rel_path(icon_raw)
            .map_err(|e| PackageError::InvalidManifest(format!("invalid icon: {e}")))?;
        let data = files.get(&norm).ok_or_else(|| {
            PackageError::InvalidManifest(format!("manifest icon `{norm}` not found in package"))
        })?;
        let mime = validate_packaged_image(&norm, data, MAX_PLUGIN_ICON_BYTES)
            .map_err(|e| PackageError::InvalidManifest(format!("invalid icon `{norm}`: {e}")))?;
        (Some(data.clone()), Some(mime.to_string()))
    } else {
        (None, None)
    };
    let wasm_digest = blake3::hash(&wasm_bytes).to_hex().to_string();
    let assets_digest = hash_fsba_assets(&files);
    let content_digest = combined_digest(
        &manifest_raw,
        &wasm_bytes,
        icon_bytes.as_deref(),
        assets_digest.as_ref(),
    );
    let has_web_ui = files.contains_key("ui/index.html");

    Ok(LoadedPackage {
        manifest,
        wasm_bytes,
        wasm_digest,
        content_digest,
        signer: signer_id.map(str::to_string),
        publisher_key,
        has_web_ui,
        icon_bytes,
        icon_mime,
    })
}

fn open_no_symlink(path: &Path) -> Result<std::fs::File, PackageError> {
    let mut opts = std::fs::OpenOptions::new();
    opts.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.custom_flags(libc::O_NOFOLLOW);
    }
    #[cfg(not(unix))]
    {
        let meta = std::fs::symlink_metadata(path)?;
        if meta.file_type().is_symlink() || !meta.is_file() {
            return Err(PackageError::UnsafePath(path.display().to_string()));
        }
    }
    let file = opts.open(path).map_err(|e| {
        #[cfg(unix)]
        if e.raw_os_error() == Some(libc::ELOOP) {
            return PackageError::UnsafePath(path.display().to_string());
        }
        PackageError::Io(e)
    })?;
    let meta = file.metadata()?;
    if !meta.is_file() {
        return Err(PackageError::UnsafePath(path.display().to_string()));
    }
    Ok(file)
}

pub(crate) fn read_bounded(
    path: &Path,
    max_bytes: usize,
    reject_symlink: bool,
) -> Result<Vec<u8>, PackageError> {
    let file = if reject_symlink {
        open_no_symlink(path)?
    } else {
        std::fs::File::open(path)?
    };
    read_file_bounded(file, max_bytes)
}

pub(crate) fn read_file_bounded(file: std::fs::File, max_bytes: usize) -> Result<Vec<u8>, PackageError> {
    let mut bytes = Vec::new();
    file.take((max_bytes as u64).saturating_add(1))
        .read_to_end(&mut bytes)?;
    if bytes.len() > max_bytes {
        return Err(PackageError::TooLarge);
    }
    Ok(bytes)
}

/// Loads an unpacked plugin directly from a local development directory
/// containing `manifest.json` and `backend.wasm`.
pub fn load_dev_dir(dir: &Path) -> Result<LoadedPackage, PackageError> {
    let manifest_path = dir.join("manifest.json");
    let manifest_file = open_no_symlink(&manifest_path).map_err(|e| match e {
        PackageError::Io(io) if io.kind() == std::io::ErrorKind::NotFound => {
            PackageError::MissingFile("manifest.json")
        }
        other => other,
    })?;
    let manifest_raw = match read_file_bounded(manifest_file, MAX_MANIFEST_BYTES) {
        Ok(b) => b,
        Err(PackageError::TooLarge) => return Err(PackageError::InvalidManifest("manifest too large".into())),
        Err(e) => return Err(e),
    };
    let manifest: Manifest =
        serde_json::from_slice(&manifest_raw).map_err(|e| PackageError::InvalidManifest(e.to_string()))?;
    manifest.validate(None)?;

    let wasm_path = dir.join("backend.wasm");
    let wasm_file = open_no_symlink(&wasm_path).map_err(|e| match e {
        PackageError::Io(io) if io.kind() == std::io::ErrorKind::NotFound => {
            PackageError::MissingFile("backend.wasm")
        }
        other => other,
    })?;
    let wasm_bytes = read_file_bounded(wasm_file, MAX_PACKAGE_BYTES)?;
    let (icon_bytes, icon_mime) = if let Some(icon_raw) = manifest.icon.as_deref() {
        let (data, mime) = read_dev_dir_image_asset(dir, icon_raw, MAX_PLUGIN_ICON_BYTES)
            .map_err(|e| match e {
                PackageError::Io(io) if io.kind() == std::io::ErrorKind::NotFound => {
                    PackageError::InvalidManifest(format!("manifest icon `{icon_raw}` not found"))
                }
                PackageError::TooLarge => {
                    PackageError::InvalidManifest(format!("manifest icon `{icon_raw}` exceeds size limit"))
                }
                other => other,
            })?;
        (Some(data), Some(mime))
    } else {
        (None, None)
    };
    let wasm_digest = blake3::hash(&wasm_bytes).to_hex().to_string();
    let assets_digest = hash_dev_assets(dir)?;
    let content_digest = combined_digest(
        &manifest_raw,
        &wasm_bytes,
        icon_bytes.as_deref(),
        assets_digest.as_ref(),
    );
    let ui_dir_ok = std::fs::symlink_metadata(dir.join("ui"))
        .map(|m| !m.file_type().is_symlink() && m.is_dir())
        .unwrap_or(false);
    let has_web_ui = ui_dir_ok
        && std::fs::symlink_metadata(dir.join("ui/index.html"))
            .map(|m| !m.file_type().is_symlink() && m.is_file())
            .unwrap_or(false);

    Ok(LoadedPackage {
        manifest,
        wasm_bytes,
        wasm_digest,
        content_digest,
        signer: None,
        publisher_key: None,
        has_web_ui,
        icon_bytes,
        icon_mime,
    })
}

/// The first-party key, or the fingerprint of its publisher's own, that signed a
/// package of [files].
fn signed_by(files: &BTreeMap<String, Vec<u8>>) -> Result<(Option<&'static str>, Option<String>), PackageError> {
    Ok(match sign::verify(files).map_err(|_| PackageError::BadSignature)? {
        sign::Signer::Unknown => (None, None),
        sign::Signer::FirstParty(id) => (Some(id), None),
        sign::Signer::Publisher(key) => (None, Some(key)),
    })
}

/// Reads and validates a packaged image asset from a `.fsba` archive.
pub fn read_fsba_image_asset(
    archive_bytes: &[u8],
    rel_path: &str,
    expected_signer: Option<&str>,
    expected_publisher_key: Option<&str>,
    max_bytes: usize,
) -> Result<(Vec<u8>, String), PackageError> {
    let norm = validate_asset_rel_path(rel_path).map_err(PackageError::UnsafePath)?;
    let files = unpack_fsba_files(archive_bytes)?;
    let (signer_id, publisher_key) = signed_by(&files)?;
    if signer_id != expected_signer || publisher_key.as_deref() != expected_publisher_key {
        return Err(PackageError::BadSignature);
    }
    let data = files
        .get(&norm)
        .ok_or_else(|| PackageError::Io(std::io::Error::new(std::io::ErrorKind::NotFound, norm.clone())))?;
    let mime = validate_packaged_image(&norm, data, max_bytes.min(MAX_PLUGIN_ASSET_BYTES))
        .map_err(PackageError::InvalidManifest)?;
    Ok((data.clone(), mime.to_string()))
}

#[cfg(unix)]
fn open_confined_file(root: &Path, norm_rel: &str) -> Result<std::fs::File, PackageError> {
    use std::ffi::CString;
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};

    let root_c = CString::new(root.as_os_str().as_encoded_bytes())
        .map_err(|_| PackageError::UnsafePath(norm_rel.to_string()))?;
    // SAFETY: `root_c` is NUL-terminated; opens the root directory read-only.
    let raw_root = unsafe {
        libc::open(
            root_c.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC,
        )
    };
    if raw_root < 0 {
        return Err(PackageError::Io(std::io::Error::last_os_error()));
    }
    // SAFETY: `raw_root` is a valid freshly opened file descriptor.
    let mut cur_dir = unsafe { OwnedFd::from_raw_fd(raw_root) };

    let segments: Vec<&str> = norm_rel.split('/').collect();
    for seg in &segments[..segments.len().saturating_sub(1)] {
        let seg_c = CString::new(*seg)
            .map_err(|_| PackageError::UnsafePath(norm_rel.to_string()))?;
        // SAFETY: `cur_dir` is a valid open directory fd; `seg_c` is NUL-terminated.
        let next = unsafe {
            libc::openat(
                cur_dir.as_raw_fd(),
                seg_c.as_ptr(),
                libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
            )
        };
        if next < 0 {
            let err = std::io::Error::last_os_error();
            if err.raw_os_error() == Some(libc::ELOOP) || err.raw_os_error() == Some(libc::ENOTDIR) {
                return Err(PackageError::UnsafePath(norm_rel.to_string()));
            }
            return Err(PackageError::Io(err));
        }
        // SAFETY: `next` is a valid freshly opened directory fd.
        cur_dir = unsafe { OwnedFd::from_raw_fd(next) };
    }

    let leaf = segments
        .last()
        .ok_or_else(|| PackageError::UnsafePath(norm_rel.to_string()))?;
    let leaf_c = CString::new(*leaf)
        .map_err(|_| PackageError::UnsafePath(norm_rel.to_string()))?;
    // SAFETY: `cur_dir` is a valid open directory fd; `leaf_c` is NUL-terminated.
    let raw_file = unsafe {
        libc::openat(
            cur_dir.as_raw_fd(),
            leaf_c.as_ptr(),
            libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_CLOEXEC | libc::O_NONBLOCK,
        )
    };
    if raw_file < 0 {
        let err = std::io::Error::last_os_error();
        if err.raw_os_error() == Some(libc::ELOOP) {
            return Err(PackageError::UnsafePath(norm_rel.to_string()));
        }
        return Err(PackageError::Io(err));
    }
    // SAFETY: `raw_file` is a valid freshly opened file descriptor.
    let file = unsafe { std::fs::File::from_raw_fd(raw_file) };
    if !file.metadata()?.is_file() {
        return Err(PackageError::UnsafePath(norm_rel.to_string()));
    }
    Ok(file)
}

/// Reads and validates an image asset from a local development directory,
/// binding each intermediate directory traversal to a retained `O_NOFOLLOW`
/// directory handle on Unix so concurrent symlink swaps cannot escape `dir`.
pub fn read_dev_dir_image_asset(
    dir: &Path,
    rel_path: &str,
    max_bytes: usize,
) -> Result<(Vec<u8>, String), PackageError> {
    let norm = validate_asset_rel_path(rel_path).map_err(PackageError::UnsafePath)?;
    let file = open_dev_asset_confined(dir, &norm)?;
    let cap = max_bytes.min(MAX_PLUGIN_ASSET_BYTES);
    let data = read_file_bounded(file, cap)?;
    let mime = validate_packaged_image(&norm, &data, cap).map_err(PackageError::InvalidManifest)?;
    Ok((data, mime.to_string()))
}

fn normalize_entry_path(p: &Path) -> Result<String, PackageError> {
    let raw = p.to_str().ok_or_else(|| PackageError::UnsafePath(p.display().to_string()))?;
    let stripped = raw.strip_prefix("./").unwrap_or(raw);
    if stripped.is_empty()
        || stripped.len() > MAX_PATH_BYTES
        || stripped.starts_with('/')
        || stripped.contains('\\')
        || !stripped
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-' | b'/'))
        || stripped
            .split('/')
            .any(|seg| seg.is_empty() || seg == "." || seg == ".." || seg.starts_with('.'))
    {
        return Err(PackageError::UnsafePath(raw.to_string()));
    }
    Ok(stripped.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::Compression;
    use flate2::write::GzEncoder;

    fn make_fsba(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut gz = GzEncoder::new(Vec::new(), Compression::fast());
        {
            let mut tar = tar::Builder::new(&mut gz);
            for (path, data) in entries {
                let mut hdr = tar::Header::new_gnu();
                hdr.set_size(data.len() as u64);
                hdr.set_mode(0o644);
                hdr.set_cksum();
                tar.append_data(&mut hdr, path, *data).unwrap();
            }
            tar.finish().unwrap();
        }
        gz.finish().unwrap()
    }

    #[test]
    fn loads_valid_fsba_and_rejects_traversal_and_duplicates() {
        let manifest = r#"{"publisher":"acme","name":"demo","version":"1.0.0","api":2,"kind":"wasm","title":{"en":"Demo","zh-CN":"演示"},"permissions":["status"]}"#.as_bytes();
        let pkg = make_fsba(&[("manifest.json", manifest), ("backend.wasm", b"\0asm\x01\0\0\0")]);
        let loaded = load_fsba(&pkg).unwrap();
        assert_eq!(loaded.manifest.id(), "acme.demo");
        assert_eq!(loaded.manifest.title_for("zh-CN"), "演示");
        assert_eq!(loaded.manifest.title_for("fr"), "Demo");
        assert!(!loaded.has_web_ui);

        let dup = make_fsba(&[("manifest.json", manifest), ("manifest.json", manifest)]);
        assert!(matches!(load_fsba(&dup), Err(PackageError::DuplicateEntry(_))));

        let mut gz = GzEncoder::new(Vec::new(), Compression::fast());
        {
            let mut tar = tar::Builder::new(&mut gz);
            let mut hdr = tar::Header::new_gnu();
            let raw_name = b"../escape.txt";
            hdr.as_gnu_mut().unwrap().name[..raw_name.len()].copy_from_slice(raw_name);
            hdr.set_size(1);
            hdr.set_mode(0o644);
            hdr.set_cksum();
            tar.append(&hdr, &b"x"[..]).unwrap();
            tar.finish().unwrap();
        }
        let bad_path = gz.finish().unwrap();
        assert!(matches!(load_fsba(&bad_path), Err(PackageError::UnsafePath(_))));
    }

    #[test]
    fn rejects_unsigned_serverbox_and_unknown_permissions() {
        let spoof = br#"{"publisher":"serverbox","name":"spoof","version":"1.0.0","api":2,"kind":"wasm","title":"Spoof"}"#;
        let pkg = make_fsba(&[("manifest.json", spoof), ("backend.wasm", b"\0asm\x01\0\0\0")]);
        assert!(matches!(load_fsba(&pkg), Err(PackageError::ReservedPublisher)));

        let bad_perm = br#"{"publisher":"acme","name":"demo","version":"1.0.0","api":2,"kind":"wasm","title":"Demo","permissions":["godmode"]}"#;
        let pkg2 = make_fsba(&[("manifest.json", bad_perm), ("backend.wasm", b"\0asm\x01\0\0\0")]);
        assert!(matches!(load_fsba(&pkg2), Err(PackageError::InvalidManifest(_))));
    }

    #[test]
    fn validates_known_and_unknown_card_slots() {
        for slot in KNOWN_CARD_SLOTS {
            let manifest = format!(
                r#"{{"publisher":"acme","name":"demo","version":"1.0.0","api":2,"kind":"wasm","title":"Demo","cardSlot":"{slot}"}}"#
            );
            let pkg = make_fsba(&[
                ("manifest.json", manifest.as_bytes()),
                ("backend.wasm", b"\0asm\x01\0\0\0"),
            ]);
            let loaded = load_fsba(&pkg).unwrap();
            assert_eq!(loaded.manifest.card_slot.as_deref(), Some(*slot));
        }

        let bad_slot = br#"{"publisher":"acme","name":"demo","version":"1.0.0","api":2,"kind":"wasm","title":"Demo","cardSlot":"sidebar"}"#;
        let pkg = make_fsba(&[("manifest.json", bad_slot), ("backend.wasm", b"\0asm\x01\0\0\0")]);
        assert!(matches!(load_fsba(&pkg), Err(PackageError::InvalidManifest(_))));
    }

    #[test]
    fn host_versions_bound_both_ends_and_each_host_apart() {
        let manifest = |min: serde_json::Value, max: serde_json::Value| -> Manifest {
            serde_json::from_value(serde_json::json!({
                "publisher": "acme", "name": "notes", "version": "1.0.0", "api": 2, "kind": "wasm",
                "title": "Notes", "minHostVersion": min, "maxHostVersion": max,
            }))
            .unwrap()
        };
        let on = |name, version| Host { name, version: HostVersion::of_host(version).unwrap() };
        let none = serde_json::json!({});

        let m = manifest(
            serde_json::json!({ "app": "1.0.2206", "monitor": "0.7.0" }),
            serde_json::json!({ "app": "1.0.2300" }),
        );
        m.validate(None).unwrap();
        for (host, version, ok) in [
            ("app", "1.0.2205", false),
            ("app", "1.0.2206", true),
            ("app", "1.0.2300", true),
            ("app", "1.0.2301", false),
            ("monitor", "0.6.9", false),
            ("monitor", "0.7.0-beta.1", true),
            ("monitor", "0.10.0", true),
            ("monitor", "9.0.0+build", true),
        ] {
            assert_eq!(m.check_host_version(on(host, version)).is_ok(), ok, "{host} {version}");
        }
        assert!(manifest(none.clone(), none.clone()).check_host_version(on("app", "0.0.1")).is_ok());

        for (min, max) in [
            (serde_json::json!({ "desktop": "1.0.0" }), none.clone()),
            (serde_json::json!({ "app": "1.0" }), none.clone()),
            (serde_json::json!({ "app": "1.0.0-beta" }), none.clone()),
            (serde_json::json!({ "app": "1.0.x" }), none.clone()),
            (none.clone(), serde_json::json!({ "app": "" })),
            (serde_json::json!({ "app": "2.0.0" }), serde_json::json!({ "app": "1.9.9" })),
        ] {
            let refused = manifest(min.clone(), max.clone()).validate(None);
            assert!(matches!(refused, Err(PackageError::InvalidManifest(_))), "{min} {max}: {refused:?}");
        }
    }

    #[test]
    fn validates_hosts_and_rejects_monitor_only_packages() {
        for hosts in [r#"[]"#, r#"["app"]"#, r#"["app","monitor"]"#] {
            let manifest = format!(
                r#"{{"publisher":"acme","name":"demo","version":"1.0.0","api":2,"kind":"wasm","title":"Demo","hosts":{hosts}}}"#
            );
            let pkg = make_fsba(&[
                ("manifest.json", manifest.as_bytes()),
                ("backend.wasm", b"\0asm\x01\0\0\0"),
            ]);
            assert!(load_fsba(&pkg).is_ok(), "hosts={hosts}");
        }

        let monitor_only = br#"{"publisher":"acme","name":"demo","version":"1.0.0","api":2,"kind":"wasm","title":"Demo","hosts":["monitor"]}"#;
        let pkg = make_fsba(&[("manifest.json", monitor_only), ("backend.wasm", b"\0asm\x01\0\0\0")]);
        assert!(matches!(load_fsba(&pkg), Err(PackageError::UnsupportedHost("app"))));

        for bad in [
            br#"{"publisher":"acme","name":"demo","version":"1.0.0","api":2,"kind":"wasm","title":"Demo","hosts":["cli"]}"#.as_slice(),
            br#"{"publisher":"acme","name":"demo","version":"1.0.0","api":2,"kind":"wasm","title":"Demo","hosts":["app","app"]}"#.as_slice(),
        ] {
            let pkg = make_fsba(&[("manifest.json", bad), ("backend.wasm", b"\0asm\x01\0\0\0")]);
            assert!(matches!(load_fsba(&pkg), Err(PackageError::InvalidManifest(_))));
        }

        assert!(supports_host(&[], "web", "monitor"));
        assert!(!supports_host(&[], "web", "app"));
        assert!(supports_host(&[], "wasm", "app"));
        assert!(supports_host(&[], "wasm", "monitor"));
    }

    #[test]
    fn validates_exec_allow_and_invocation() {
        assert!(validate_exec_allow(&["/usr/bin/ps".into(), "uptime".into()]).is_ok());
        for bad in [
            "sh", "/bin/bash", "bash5", "zsh-5.9", "busybox-static", "busybox_static",
            "python3.12", "python_3.12", "sh.distrib", "coreutils", "expect", "socat",
            "pwsh.exe", "run.cmd", "setup.bat", "tool.com", "script.py", "env", "xargs",
            "sudo", "find", "awk", "sed", "a b", "../bin/ls", "bin/tool", "-c", "--help", "",
            r"\\attacker.example\share\evil", "//attacker.example/share/evil",
            r"sub\tool", r"C:\Windows\System32\ping.exe",
            "C:tool",
        ] {
            assert!(validate_exec_allow(&[bad.into()]).is_err(), "expected reject for {bad:?}");
        }
        let allow = vec!["/usr/bin/ps".into()];
        assert!(validate_exec_invocation(&["/usr/bin/ps".into(), "-ef".into()], &allow).is_ok());
        assert!(validate_exec_invocation(&["ps".into()], &allow).is_err());
        assert!(validate_exec_invocation(&[], &allow).is_err());
        assert!(validate_exec_invocation(&["/usr/bin/ps".into(), "a\0b".into()], &allow).is_err());
    }

    #[test]
    fn localized_text_maps_zh_and_zh_cn_both_ways() {
        let zh_only = serde_json::json!({ "en": "Hello", "zh": "你好", "zh-TW": "你好嗎" });
        assert_eq!(localized_text(&zh_only, "zh"), Some("你好".into()));
        assert_eq!(localized_text(&zh_only, "zh-CN"), Some("你好".into()));
        assert_eq!(localized_text(&zh_only, "zh-Hans-CN"), Some("你好".into()));
        assert_eq!(localized_text(&zh_only, "zh-HK"), Some("你好嗎".into()));

        let zh_cn_only = serde_json::json!({ "en": "Hello", "zh-CN": "你好" });
        assert_eq!(localized_text(&zh_cn_only, "zh"), Some("你好".into()));
        assert_eq!(localized_text(&zh_cn_only, "zh-SG"), Some("你好".into()));
        assert_eq!(localized_text(&zh_cn_only, "zh-MY"), Some("你好".into()));
        assert_eq!(localized_text(&zh_cn_only, "zh-Hans"), Some("你好".into()));
        let both = serde_json::json!({ "en": "Hello", "zh-CN": "旧", "zh": "新" });
        assert_eq!(localized_text(&both, "zh-SG"), Some("新".into()));
    }

    #[test]
    fn loads_and_validates_packaged_manifest_icon_and_assets() {
        const TINY_PNG: &[u8] = &[
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
            0x89,
        ];
        let manifest = br#"{"publisher":"acme","name":"demo","version":"1.0.0","api":2,"kind":"wasm","title":"Demo","icon":"assets/icon.png"}"#;
        let pkg = make_fsba(&[
            ("manifest.json", manifest),
            ("backend.wasm", b"\0asm\x01\0\0\0"),
            ("assets/icon.png", TINY_PNG),
            ("assets/banner.svg", br#"<svg xmlns="http://www.w3.org/2000/svg"><rect width="4" height="4"/></svg>"#),
        ]);
        let loaded = load_fsba(&pkg).unwrap();
        assert_eq!(loaded.manifest.icon.as_deref(), Some("assets/icon.png"));
        assert_eq!(loaded.icon_bytes.as_deref(), Some(TINY_PNG));
        assert_eq!(loaded.icon_mime.as_deref(), Some("image/png"));

        let (asset_bytes, asset_mime) =
            read_fsba_image_asset(&pkg, "assets/banner.svg", None, None, MAX_PLUGIN_ASSET_BYTES).unwrap();
        assert_eq!(asset_mime, "image/svg+xml");
        assert!(asset_bytes.starts_with(b"<svg"));

        // Missing declared icon fails manifest validation.
        let missing_icon = make_fsba(&[
            ("manifest.json", manifest),
            ("backend.wasm", b"\0asm\x01\0\0\0"),
        ]);
        assert!(matches!(load_fsba(&missing_icon), Err(PackageError::InvalidManifest(_))));

        // Spoofed PNG magic bytes fail validation.
        let bad_magic = make_fsba(&[
            ("manifest.json", manifest),
            ("backend.wasm", b"\0asm\x01\0\0\0"),
            ("assets/icon.png", b"not a real png"),
        ]);
        assert!(matches!(load_fsba(&bad_magic), Err(PackageError::InvalidManifest(_))));
    }

    #[test]
    fn dev_dir_enforces_asset_limits_and_subsecond_fingerprint() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path();
        std::fs::write(
            dir.join("manifest.json"),
            br#"{"publisher":"acme","name":"devlim","version":"1.0.0","api":2,"kind":"wasm","title":"Dev"}"#,
        )
        .unwrap();
        std::fs::write(dir.join("backend.wasm"), b"\0asm\x01\0\0\0").unwrap();
        let assets = dir.join("assets");
        std::fs::create_dir(&assets).unwrap();

        // Subsecond same-size edit within the same second changes fingerprint_dev_dir.
        let svg_a = br#"<svg xmlns="http://www.w3.org/2000/svg"><rect width="1" height="1"/></svg>"#;
        let svg_b = br#"<svg xmlns="http://www.w3.org/2000/svg"><rect width="2" height="2"/></svg>"#;
        assert_eq!(svg_a.len(), svg_b.len());
        let banner = assets.join("banner.svg");
        std::fs::write(&banner, svg_a).unwrap();
        let t1 = std::time::UNIX_EPOCH + std::time::Duration::new(1_700_000_000, 100_000_000);
        let t2 = std::time::UNIX_EPOCH + std::time::Duration::new(1_700_000_000, 600_000_000);
        std::fs::OpenOptions::new().write(true).open(&banner).unwrap().set_modified(t1).unwrap();
        let fp1 = fingerprint_dev_dir(dir);
        std::fs::write(&banner, svg_b).unwrap();
        std::fs::OpenOptions::new().write(true).open(&banner).unwrap().set_modified(t2).unwrap();
        let fp2 = fingerprint_dev_dir(dir);
        assert_ne!(fp1, fp2, "same-size subsecond asset edit must change dev fingerprint");

        // Exceeding MAX_DEV_ASSET_FILES (256) is explicitly rejected by load_dev_dir.
        for i in 0..MAX_DEV_ASSET_FILES {
            std::fs::write(assets.join(format!("img_{i:03}.svg")), svg_a).unwrap();
        }
        // banner.svg + 256 img_*.svg = 257 files > MAX_DEV_ASSET_FILES
        assert!(matches!(load_dev_dir(dir), Err(PackageError::TooLarge)));
        let fp_overflow = fingerprint_dev_dir(dir);
        assert_ne!(fp2, fp_overflow);

        // Clean back to a single deep nested path exceeding MAX_ASSET_SUBDIR_DEPTH.
        std::fs::remove_dir_all(&assets).unwrap();
        let mut deep = assets.clone();
        for i in 0..=MAX_ASSET_SUBDIR_DEPTH {
            deep = deep.join(format!("d{i}"));
        }
        std::fs::create_dir_all(&deep).unwrap();
        std::fs::write(deep.join("deep.svg"), svg_a).unwrap();
        assert!(matches!(load_dev_dir(dir), Err(PackageError::TooLarge)));
        assert!(validate_asset_rel_path("assets/d0/d1/d2/d3/d4/d5/d6/d7/d8/deep.svg").is_err());
        assert!(validate_asset_rel_path("assets/d0/d1/d2/d3/d4/d5/d6/d7/ok.svg").is_ok());
    }
}
