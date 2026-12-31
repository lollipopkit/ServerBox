//! `/api/v1/apps*` — desk apps the operator installs (`docs/src/content/docs/development/desk-app-reference.md`).
//!
//! - `GET /apps`: the installed apps, approved or waiting for approval.
//! - `POST /apps`: a package (`.fsba`, a gzipped tar) as the body.
//!   Checked whole, then stored waiting for approval; a new version of an
//!   installed app keeps its approval only when it asks for nothing more.
//! - `PUT /apps/{id}/approval` (password): approves exactly the
//!   permissions the manifest lists.
//! - `DELETE /apps/{id}` (password).
//! - `GET /apps/{id}/launch`: where the panel loads the app's UI from: a
//!   ticketed path, since an iframe sends no bearer header.
//! - `GET /apps/{id}/ui/{ticket}/{path}`: the bundle's files, sandboxed by
//!   their CSP so they run in an opaque origin even when opened directly; and
//!   [`FRAME_PAGE`], the page that holds the app's own.
//!
//! # Trust
//!
//! An app's code never runs in the panel's own origin (it could read the
//! session token there): the panel frames it with `sandbox="allow-scripts"`
//! and the files carry `Content-Security-Policy: sandbox …; connect-src
//! 'none'`, so the bundle reaches nothing but the desk's message bridge, which
//! [`FRAME_PAGE`] hands on.
//! Approving one asks for the password again. The files live in the
//! database, which the file API never reaches (`fs_roots::Protected`), so
//! it cannot rewrite approved code.
//!
//! A `web` app is UI only: its permissions are the desk's (`notifications`,
//! `background`). A `wasm` app (API 2) adds `backend.wasm`, a component the
//! agent runs (`apps::runtime`, `api::app_backend`), and may ask for what
//! that reaches (`status`, `process`, `root`), each still bounded by the
//! transport rule.

use crate::api::WebError;
use crate::api::json::{Body, Max};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::io::Read;
use std::sync::{Arc, LazyLock};

use aws_lc_rs::hmac;
use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use ntex::http::StatusCode;
use ntex::web::{self, HttpRequest, HttpResponse};
use serde::{Deserialize, Serialize};
use sbm_app_runtime::breaker::Tripped;
use sbm_app_runtime::hooks::{HookEvent, VersionChange};
use sbm_app_runtime::revocation::Revocations;
use sbm_app_runtime::watch::validate_watch;
use sha2::{Digest, Sha256};

use crate::apps::Apps;
use crate::apps::catalog::{DeskCatalog, Listing, Offered, replaces};
use crate::apps::hooks;
use crate::apps::settings;
use crate::apps::sign::{Signer, same_publisher_key, verify};
use crate::core::app_id;
use crate::core::blobs::Blobs;
use super::admin::{Reauth, reauth};
use super::authz;
use super::server::AppState;
use crate::utils::lock::LockExt;
use super::desk::{DeskEvent, Level, Source};
use super::ws::audit::{Action, Event, Kind, Outcome};

/// The upload, compressed.
pub const MAX_PACKAGE_BYTES: usize = 20 << 20;
/// Everything in it, uncompressed: read and counted entry by entry, so a
/// small archive that inflates without end is refused at this point.
const MAX_UNPACKED_BYTES: u64 = 20 << 20;
const MAX_FILES: usize = 2000;
/// Room for the archive's own headers on top of the files' bytes.
const HEADER_ALLOWANCE: u64 = 4 << 20;
const MAX_PATH_BYTES: usize = 200;
const MAX_MANIFEST_BYTES: u64 = 64 << 10;
/// How long a launch ticket opens the UI for.
const TICKET_SECS: i64 = 12 * 3600;
/// `web`: API 1 or 2 (the same). `wasm`: API 2, a component backend; API 1's
/// core module is refused (TODO: drop API 1 once no `web` package names it).
const WEB_APIS: &[u32] = &[1, 2];
const WASM_API: u32 = 2;

/// What a `web` app may ask for. A backend's come with `wasm`: the status
/// sample, programs as the agent's account, scripts as root (with a sudo
/// password the desk asks for each time), Agent mode's providers and keys,
/// HTTP from the agent.
const WEB_PERMISSIONS: &[&str] = &["notifications", "background"];
const WASM_PERMISSIONS: &[&str] = sbm_app_runtime::package::KNOWN_PERMISSIONS;
const TONES: &[&str] = &["berry", "soft", "ink", "sky", "teal", "violet", "amber", "leaf", "pale", "bright", "mist"];

// -----------------------------------------------------------------------------
// Manifest (unified with `sbm_app_runtime::package::Manifest`)
// -----------------------------------------------------------------------------

pub use sbm_app_runtime::package::{Manifest, ManifestOpens as Opens, ManifestSize as Size};

/// Why a package was refused: a stable code, and the entry when there is one.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Refusal {
    pub error: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
}

fn refused(error: &'static str) -> Refusal {
    Refusal { error, path: None }
}

fn refused_at(error: &'static str, path: &str) -> Refusal {
    Refusal { error, path: Some(path.chars().take(MAX_PATH_BYTES).collect()) }
}

fn short_text(text: &str, max: usize) -> bool {
    (1..=max).contains(&text.chars().count()) && !text.chars().any(char::is_control)
}

/// A string of at most [max] bytes, or such strings by locale with `en`.
fn localized(text: &serde_json::Value, max: usize) -> bool {
    match text {
        serde_json::Value::String(t) => short_text(t, max),
        serde_json::Value::Object(map) => {
            map.contains_key("en")
                && map.len() <= 32
                && map.iter().all(|(locale, t)| short_text(locale, 16) && t.as_str().is_some_and(|t| short_text(t, max)))
        }
        _ => false,
    }
}

fn valid_size(s: &Size) -> bool {
    (200..=4000).contains(&s.width) && (150..=4000).contains(&s.height)
}

/// [first_party]: the package carries a first-party signature
/// (`apps::sign`), the one way to use the panel's own publisher.
pub fn check_manifest(m: &Manifest, first_party: bool) -> Result<(), Refusal> {
    if (m.publisher == app_id::BUILT_IN_PUBLISHER && !first_party) || app_id::make(&m.publisher, &m.name).is_none() {
        return Err(refused("invalidId"));
    }
    if !short_text(&m.version, 64) {
        return Err(refused("invalidVersion"));
    }
    let (allowed, api_ok) = match m.kind.as_str() {
        "web" => (WEB_PERMISSIONS, WEB_APIS.contains(&m.api)),
        "wasm" => (WASM_PERMISSIONS, m.api == WASM_API),
        _ => return Err(refused("invalidKind")),
    };
    if !api_ok {
        return Err(refused("unsupportedApi"));
    }
    if !localized(&m.title, 64) {
        return Err(refused("invalidTitle"));
    }
    if m.description.as_ref().is_some_and(|d| !localized(d, 600)) {
        return Err(refused("invalidDescription"));
    }
    if !(1..=64).contains(&m.glyph.len()) || !m.glyph.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_') {
        return Err(refused("invalidGlyph"));
    }
    if !TONES.contains(&m.tone.as_str()) {
        return Err(refused("invalidTone"));
    }
    if let Some(icon) = m.icon.as_deref()
        && sbm_app_runtime::image::validate_asset_rel_path(icon).is_err()
    {
        return Err(refused("invalidIcon"));
    }
    let mut seen = HashSet::new();
    for p in &m.permissions {
        if !allowed.contains(&p.as_str()) {
            return Err(refused("invalidPermission"));
        }
        if !seen.insert(p) {
            return Err(refused("invalidPermission"));
        }
    }
    if sbm_app_runtime::package::validate_exec_allow(&m.exec_allow).is_err() {
        return Err(refused("invalidExecAllow"));
    }
    if sbm_app_runtime::net::validate_http_allow(&m.http_allow).is_err() {
        return Err(refused("invalidHttpAllow"));
    }
    // A `web` app has no backend to read one.
    if sbm_app_runtime::settings::validate_settings(&m.settings).is_err() || (m.kind == "web" && !m.settings.is_empty()) {
        return Err(refused("invalidSettings"));
    }
    if sbm_app_runtime::commands::validate_commands(&m.commands).is_err() || (m.kind == "web" && !m.commands.is_empty()) {
        return Err(refused("invalidCommands"));
    }
    if validate_watch(&m.watch_metrics, &m.permissions).is_err() || (m.kind == "web" && !m.watch_metrics.is_empty()) {
        return Err(refused("invalidWatchMetrics"));
    }
    if m.guards.as_ref().is_some_and(|g| m.kind == "web" || g.validate(&m.permissions).is_err()) {
        return Err(refused("invalidGuards"));
    }
    if sbm_app_runtime::deps::validate_dependencies(&m.dependencies).is_err() {
        return Err(refused("invalidDependencies"));
    }
    if m.instances.is_some_and(|n| !(1..=8).contains(&n)) {
        return Err(refused("invalidInstances"));
    }
    if m.size.as_ref().is_some_and(|s| !valid_size(s)) || m.min_size.as_ref().is_some_and(|s| !valid_size(s)) {
        return Err(refused("invalidSize"));
    }
    if let Some(opens) = &m.opens {
        let ext_ok = opens.ext.len() <= 32
            && opens.ext.iter().all(|e| e == "*" || ((1..=16).contains(&e.len()) && e.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())));
        if !ext_ok {
            return Err(refused("invalidOpens"));
        }
    }
    if m.keywords.len() > 16 || !m.keywords.iter().all(|k| short_text(k, 32)) {
        return Err(refused("invalidKeywords"));
    }
    if m.os.len() > 16 || !m.os.iter().all(|o| (1..=32).contains(&o.len()) && o.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b"._-".contains(&b))) {
        return Err(refused("invalidOs"));
    }
    if m.card_slot.as_deref().is_some_and(|s| !sbm_app_runtime::package::KNOWN_CARD_SLOTS.contains(&s)) {
        return Err(refused("invalidCardSlot"));
    }
    if sbm_app_runtime::package::validate_hosts(&m.hosts).is_err() {
        return Err(refused("invalidHosts"));
    }
    if !m.supports_host("monitor") {
        return Err(refused("unsupportedHost"));
    }
    if sbm_app_runtime::package::validate_host_versions(&m.min_host_version, &m.max_host_version).is_err() {
        return Err(refused("invalidHostVersion"));
    }
    if m.check_host_version(crate::apps::host()).is_err() {
        return Err(refused("unsupportedHostVersion"));
    }
    Ok(())
}

// -----------------------------------------------------------------------------
// Package
// -----------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Package {
    pub manifest: Manifest,
    /// By path relative to the package root: `ui/index.html`, `LICENSE`.
    pub files: BTreeMap<String, Vec<u8>>,
    pub sha256: String,
    /// The first-party key that signed it (`apps::sign`); none for an
    /// unknown publisher.
    pub signed_by: Option<&'static str>,
    /// Fingerprint of the publisher's own key, when it signed it.
    pub publisher_key: Option<String>,
}

/// A path inside a package: relative, `/`-separated, plain components.
fn valid_entry_path(path: &str) -> bool {
    (1..=MAX_PATH_BYTES).contains(&path.len())
        && path.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-' | b'/'))
        && path.split('/').all(|c| !c.is_empty() && c != "." && c != ".." && !c.starts_with('.'))
}

/// What may sit at a package's top: the UI, packaged assets, the manifest, notices.
fn allowed_top(path: &str) -> bool {
    path == "manifest.json"
        || path == "backend.wasm"
        || path.starts_with("ui/")
        || path.starts_with("assets/")
        || ["LICENSE", "README.md", "NOTICE", crate::apps::sign::SIGNATURE_FILE].contains(&path)
}

/// Reads and checks a whole package. Nothing is stored before every entry
/// and the manifest are known good.
pub fn read_package(bytes: &[u8]) -> Result<Package, Refusal> {
    if bytes.len() > MAX_PACKAGE_BYTES {
        return Err(refused("tooLarge"));
    }
    let sha256 = hex::encode(Sha256::digest(bytes));
    // Everything inflated is bounded here, headers included (+1 byte sentinel so
    // an archive ending right on a tar block boundary still fails `tooLarge`).
    let inflated = flate2::read::GzDecoder::new(bytes).take(MAX_UNPACKED_BYTES + HEADER_ALLOWANCE + 1);
    let mut archive = tar::Archive::new(inflated);
    let mut files = BTreeMap::new();
    let mut total: u64 = 0;
    let mut seen = 0usize;
    {
        let entries = archive.entries().map_err(|_| refused("notAPackage"))?;
        for entry in entries {
            let mut entry = entry.map_err(|_| refused("notAPackage"))?;
            // Directories and every other entry count too.
            seen += 1;
            if seen > MAX_FILES {
                return Err(refused("tooManyFiles"));
            }
            let raw = entry.path_bytes();
            let path = std::str::from_utf8(&raw).map_err(|_| refused("invalidPath"))?.trim_start_matches("./").to_string();
            let kind = entry.header().entry_type();
            if kind.is_dir() {
                continue;
            }
            if !kind.is_file() {
                // Links, devices, and the rest.
                return Err(refused_at("notAFile", &path));
            }
            if !valid_entry_path(&path) {
                return Err(refused_at("invalidPath", &path));
            }
            if !allowed_top(&path) {
                return Err(refused_at("unexpectedFile", &path));
            }
            // The header's size is a claim; the reader is bounded by what is
            // left of the budget either way.
            let left = MAX_UNPACKED_BYTES - total;
            let mut data = Vec::new();
            (&mut entry).take(left + 1).read_to_end(&mut data).map_err(|_| refused("notAPackage"))?;
            total += data.len() as u64;
            if total > MAX_UNPACKED_BYTES {
                return Err(refused("tooLarge"));
            }
            if files.insert(path.clone(), data).is_some() {
                return Err(refused_at("duplicateFile", &path));
            }
        }
    }
    if archive.into_inner().limit() == 0 {
        return Err(refused("tooLarge"));
    }
    let raw = files.get("manifest.json").ok_or_else(|| refused("noManifest"))?;
    if raw.len() as u64 > MAX_MANIFEST_BYTES {
        return Err(refused("invalidManifest"));
    }
    let manifest: Manifest = serde_json::from_slice(raw).map_err(|_| refused("invalidManifest"))?;
    let (signed_by, publisher_key) = match verify(&files).map_err(refused)? {
        Signer::Unknown => (None, None),
        Signer::FirstParty(id) => (Some(id), None),
        Signer::Publisher(key) => (None, Some(key)),
    };
    check_manifest(&manifest, signed_by.is_some())?;
    if manifest.kind != "wasm" && !files.contains_key("ui/index.html") {
        return Err(refused("noEntry"));
    }
    // A backend is what `wasm` means, and only `wasm` brings one.
    if files.contains_key("backend.wasm") != (manifest.kind == "wasm") {
        return Err(refused("backendMismatch"));
    }
    if let Some(icon_raw) = manifest.icon.as_deref() {
        let norm = sbm_app_runtime::image::validate_asset_rel_path(icon_raw)
            .map_err(|_| refused("invalidIcon"))?;
        let data = files.get(&norm).ok_or_else(|| refused_at("invalidIcon", &norm))?;
        sbm_app_runtime::image::validate_packaged_image(
            &norm,
            data,
            sbm_app_runtime::image::MAX_PLUGIN_ICON_BYTES,
        )
        .map_err(|_| refused_at("invalidIcon", &norm))?;
    }
    Ok(Package { manifest, files, sha256, signed_by, publisher_key })
}

/// Evicts resident backend cell for `(app_id, sha)` if [app_id] no longer
/// references [sha], and evicts shared `.cwasm`/spec caches for [sha] only if
/// no installed app still references that `backend.wasm` digest.
async fn forget_if_unused(state: &AppState, app_id: &str, sha: &str) {
    let app_uses: bool = sqlx::query_scalar(
        "SELECT COUNT(*) > 0 FROM desk_app_file WHERE app_id = ? AND path = 'backend.wasm' AND sha256 = ?",
    )
    .bind(app_id)
    .bind(sha)
    .fetch_one(&state.db)
    .await
    .unwrap_or(true);
    if !app_uses {
        state.apps.forget_app_backend(app_id, Some(sha));
    }
    let still_used: bool = sqlx::query_scalar(
        "SELECT COUNT(*) > 0 FROM desk_app_file WHERE path = 'backend.wasm' AND sha256 = ?",
    )
    .bind(sha)
    .fetch_one(&state.db)
    .await
    .unwrap_or(true);
    if !still_used {
        state.apps.forget(sha);
    }
}

/// The digest of [package]'s `backend.wasm`, as the blob store names it.
fn backend_sha_of(package: &Package) -> Option<String> {
    package.files.get("backend.wasm").map(|b| hex::encode(Sha256::digest(b)))
}

/// The type a served file is given, by extension. Anything else is served
/// as bytes, which a browser will not run.
fn mime_of(path: &str) -> &'static str {
    match path.rsplit_once('.').map(|(_, e)| e.to_ascii_lowercase()).as_deref() {
        Some("html") => "text/html; charset=utf-8",
        Some("js" | "mjs") => "text/javascript; charset=utf-8",
        Some("css") => "text/css; charset=utf-8",
        Some("json") => "application/json",
        Some("svg") => "image/svg+xml",
        Some("png") => "image/png",
        Some("jpg" | "jpeg") => "image/jpeg",
        Some("webp") => "image/webp",
        Some("gif") => "image/gif",
        Some("woff2") => "font/woff2",
        Some("woff") => "font/woff",
        Some("wasm") => "application/wasm",
        Some("txt" | "md") => "text/plain; charset=utf-8",
        _ => "application/octet-stream",
    }
}

/// What a served file may do: run its own scripts in an opaque origin and
/// load from its own bundle, nothing else.
const UI_CSP: &str = "sandbox allow-scripts allow-forms; default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; \
style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' data:; media-src 'self' data: blob:; \
connect-src 'none'; form-action 'none'; base-uri 'none'; object-src 'none'";

/// What `launch` points the panel at: a page of the agent's that frames the
/// app's `index.html`. No package has a file of this name
/// ([`valid_entry_path`]).
///
/// A page's CSP says what it may load, not where it may go: an app framed by
/// the panel itself could leave for any address, taking what it knows with it,
/// and one that left before it had loaded was given the desk's message bridge
/// there. `frame-src` binds the frames of the page that carries it, so the
/// app's frame stays on this agent.
const FRAME_PAGE: &str = ".frame.html";

/// Hands the bridge's port the panel gives this page to the app's once. An app
/// that navigates to another page is torn down immediately and replaced with
/// `about:blank`, which triggers the panel's second-load guard without running
/// the app a second time.
const FRAME_SCRIPT: &str = "\
const app = document.createElement('iframe')
let loads = 0
let handed = false
app.onload = () => {
  if (++loads > 1) {
    handed = true
    app.remove()
    location.replace('about:blank')
  }
}
addEventListener('message', (e) => {
  if (!handed && loads <= 1 && e.source === parent && e.ports[0] && app.contentWindow) {
    handed = true
    app.contentWindow.postMessage(e.data, '*', [e.ports[0]])
  }
})
app.title = document.title
app.referrerPolicy = 'no-referrer'
app.setAttribute('sandbox', 'allow-scripts allow-forms')
app.src = 'index.html'
document.body.append(app)
";

fn frame_page(id: &str) -> HttpResponse {
    static CSP: LazyLock<String> = LazyLock::new(|| {
        let script = STANDARD.encode(Sha256::digest(FRAME_SCRIPT));
        format!(
            "sandbox allow-scripts allow-forms; default-src 'none'; script-src 'sha256-{script}'; \
             style-src 'unsafe-inline'; frame-src 'self'; form-action 'none'; base-uri 'none'"
        )
    });
    // The id is an installed app's: letters, digits, dots and dashes.
    let page = format!(
        "<!doctype html><html><head><meta charset=\"utf-8\"><title>{id}</title>\
         <style>html,body{{height:100%;margin:0}}iframe{{display:block;width:100%;height:100%;border:0}}</style></head>\
         <body><script>{FRAME_SCRIPT}</script></body></html>"
    );
    HttpResponse::Ok()
        .content_type("text/html; charset=utf-8")
        .header("content-security-policy", CSP.as_str())
        .header("x-content-type-options", "nosniff")
        .header("referrer-policy", "no-referrer")
        .header("cache-control", "no-store")
        .body(page)
}

// -----------------------------------------------------------------------------
// Launch tickets
// -----------------------------------------------------------------------------

fn ticket_key(state: &AppState) -> hmac::Key {
    // Derived, so the JWT secret itself signs nothing but tokens.
    let root = hmac::Key::new(hmac::HMAC_SHA256, state.config.get_jwt_secret().as_bytes());
    let derived = hmac::sign(&root, b"sbm desk app ui ticket v1");
    hmac::Key::new(hmac::HMAC_SHA256, derived.as_ref())
}

fn ticket_message(app: &str, package: &str, owner_since: i64, expires: i64) -> Vec<u8> {
    format!("{app}\n{package}\n{owner_since}\n{expires}").into_bytes()
}

/// `<expiry>.<mac>`: opens [app]'s package [package] (its sha256) until the
/// expiry; a new package or a password change (`owner_since`) invalidates all
/// previously minted tickets immediately.
pub fn mint_ticket(state: &AppState, app: &str, package: &str, owner_since: i64, now: i64) -> String {
    let expires = now + TICKET_SECS;
    let tag = hmac::sign(&ticket_key(state), &ticket_message(app, package, owner_since, expires));
    format!("{expires}.{}", hex::encode(tag.as_ref()))
}

pub fn ticket_ok(state: &AppState, ticket: &str, app: &str, package: &str, owner_since: i64, now: i64) -> bool {
    let Some((expires, mac)) = ticket.split_once('.') else { return false };
    let Ok(expires) = expires.parse::<i64>() else { return false };
    let Ok(mac) = hex::decode(mac) else { return false };
    expires > now
        && expires <= now + TICKET_SECS
        && hmac::verify(&ticket_key(state), &ticket_message(app, package, owner_since, expires), &mac).is_ok()
}

// -----------------------------------------------------------------------------
// Storage
// -----------------------------------------------------------------------------

#[derive(Debug, Serialize)]
pub struct Installed {
    pub id: String,
    pub version: String,
    /// Of the package: what an approval names, so it approves exactly the
    /// code the operator saw.
    pub sha256: String,
    pub manifest: Manifest,
    /// Null while waiting for approval.
    pub approved_permissions: Option<Vec<String>>,
    /// Its commands agents may run (`PUT /apps/{id}/agent`).
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub agent_commands: Vec<String>,
    pub installed_at: String,
    pub approved_at: Option<String>,
    /// The first-party key that signed the package; null for an unknown
    /// publisher.
    pub signed_by: Option<String>,
    /// Fingerprint of the publisher's own key, when it signed the package: its
    /// other apps and the next versions have to be signed with it too.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub publisher_key: Option<String>,
    /// True when the package renders through the declarative native UI tree
    /// (`POST /apps/{id}/ui`) rather than an iframe bundle (`ui/index.html`).
    #[serde(default)]
    pub native_ui: bool,
    /// Why nothing of it runs, when it kept failing: until it is resumed
    /// (`POST /apps/{id}/resume`), replaced or approved.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stopped: Option<Tripped>,
    /// Why ServerBox withdrew this version, when it did (a text, or one by
    /// locale): nothing of it runs until it is replaced.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub revoked: Option<serde_json::Value>,
    /// The version `POST /apps/{id}/rollback` puts back.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub previous_version: Option<String>,
    /// The version it was rolled back from, which the agent does not install
    /// again on its own.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rolled_back_from: Option<String>,
}

type Row = (
    String,
    String,
    String,
    String,
    Option<String>,
    String,
    Option<String>,
    Option<String>,
    bool,
    Option<String>,
    Option<String>,
    Option<String>,
    Option<String>,
);

fn installed(row: Row) -> Option<Installed> {
    let (id, version, sha256, manifest, approved, installed_at, approved_at, signed_by, native_ui, previous_version, rolled_back_from, publisher_key, agent_commands) = row;
    let manifest = match serde_json::from_str(&manifest) {
        Ok(m) => m,
        Err(e) => {
            tracing::warn!(app = %id, "desk app manifest JSON unreadable: {e}");
            return None;
        }
    };
    let approved_permissions = match approved {
        Some(a) => match serde_json::from_str(&a) {
            Ok(perms) => Some(perms),
            Err(e) => {
                tracing::warn!(app = %id, "desk app approved_permissions JSON unreadable: {e}");
                return None;
            }
        },
        None => None,
    };
    Some(Installed {
        id,
        version,
        sha256,
        manifest,
        approved_permissions,
        agent_commands: agent_commands.and_then(|c| serde_json::from_str(&c).ok()).unwrap_or_default(),
        installed_at,
        approved_at,
        signed_by,
        publisher_key,
        native_ui,
        stopped: None,
        revoked: None,
        previous_version,
        rolled_back_from,
    })
}

macro_rules! select {
    ($tail:literal) => {
        concat!(
            "SELECT app_id, version, sha256, manifest, approved_permissions, installed_at, approved_at, signed_by, \
             NOT EXISTS (SELECT 1 FROM desk_app_file f WHERE f.app_id = desk_app_package.app_id AND f.path = 'ui/index.html'), \
             (SELECT p.version FROM desk_app_previous p WHERE p.app_id = desk_app_package.app_id), rolled_back_from, publisher_key, agent_commands \
             FROM desk_app_package ",
            $tail
        )
    };
}

pub(super) async fn load(db: &sqlx::SqlitePool, id: &str) -> Result<Option<Installed>, sqlx::Error> {
    load_on(db, id).await
}

async fn load_on<'e, E: sqlx::Executor<'e, Database = sqlx::Sqlite>>(db: E, id: &str) -> Result<Option<Installed>, sqlx::Error> {
    let row = sqlx::query_as::<_, Row>(select!("WHERE app_id = ?")).bind(id).fetch_optional(db).await?;
    Ok(row.and_then(installed))
}

/// Returns `(installed, has_metrics_permission)` for `[app_id]`.
pub(crate) async fn app_metrics_state(db: &sqlx::SqlitePool, app_id: &str) -> (bool, bool) {
    let row: Option<(Option<String>,)> = sqlx::query_as(
        "SELECT approved_permissions FROM desk_app_package WHERE app_id = ?",
    )
    .bind(app_id)
    .fetch_optional(db)
    .await
    .ok()
    .flatten();
    match row {
        None => (false, false),
        Some((approved,)) => {
            let has_metrics = approved
                .and_then(|raw| serde_json::from_str::<Vec<String>>(&raw).ok())
                .is_some_and(|perms| perms.iter().any(|p| p == "metrics"));
            (true, has_metrics)
        }
    }
}

/// Who stores a package, and so what it is granted.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Install {
    /// An upload, or the catalog's package without a password: its approval
    /// stays only for the very same package (an upload needs no password; an
    /// approval does, so new code always waits for one).
    Upload,
    /// The admin installing with the password, approving exactly what the
    /// manifest asks for.
    Approved,
    /// The agent itself, for a first-party package it ships: approved as
    /// asked, unless the admin uninstalled the app (`desk_app_declined`).
    Agent,
}

/// The installed version a package takes the place of.
#[derive(sqlx::FromRow)]
struct Replaced {
    version: String,
    sha256: String,
    manifest: String,
    approved_permissions: Option<String>,
    agent_commands: Option<String>,
    signed_by: Option<String>,
    publisher_key: Option<String>,
    rolled_back_from: Option<String>,
    previous_approved_version: Option<String>,
}

/// Retains previously allowed `agent_commands` across a same-publisher package
/// transition only when permissions/allowlists did not widen and each command's
/// agent-consent contract (`title`, `description`, `contexts`, `destructive`,
/// `args`, `agent: true`) is unchanged.
fn retain_agent_commands(
    old_manifest_json: &str,
    old_agent_commands: Option<&str>,
    new_manifest: &Manifest,
) -> Option<String> {
    let allowed: Vec<String> = serde_json::from_str(old_agent_commands?).ok()?;
    if allowed.is_empty() {
        return None;
    }
    let old: Manifest = serde_json::from_str(old_manifest_json).ok()?;
    let widened = new_manifest.permissions.iter().any(|p| !old.permissions.contains(p))
        || sbm_app_runtime::package::exec_allow_widened(&old.exec_allow, &new_manifest.exec_allow)
        || sbm_app_runtime::package::http_allow_widened(&old.http_allow, &new_manifest.http_allow)
        || sbm_app_runtime::package::guards_widened(old.guards.as_ref(), new_manifest.guards.as_ref());
    if widened {
        return None;
    }
    let kept: BTreeSet<String> = allowed
        .into_iter()
        .filter(|id| {
            let Some(old_cmd) = old.commands.iter().find(|c| c.id == *id) else {
                return false;
            };
            let Some(new_cmd) = new_manifest.commands.iter().find(|c| c.id == *id) else {
                return false;
            };
            sbm_app_runtime::commands::same_agent_contract(old_cmd, new_cmd)
        })
        .collect();
    (!kept.is_empty()).then(|| serde_json::json!(kept).to_string())
}

/// Which version of an app a package is, and who signed it: what decides where
/// it may stand.
#[derive(Clone, Copy)]
struct Origin<'a> {
    version: &'a str,
    signed_by: Option<&'a str>,
    publisher_key: Option<&'a str>,
}

impl Package {
    fn origin(&self) -> Origin<'_> {
        Origin { version: &self.manifest.version, signed_by: self.signed_by, publisher_key: self.publisher_key.as_deref() }
    }
}

/// Whether [package] may be the installed version of [id] now: not withdrawn, and
/// signed as the version it replaces and as its publisher's other apps are.
async fn admit(db: &mut sqlx::SqliteConnection, apps: &Apps, id: &str, package: Origin<'_>) -> Result<(), PutError> {
    if apps.withdrawn(id, package.version, package.publisher_key).is_some() {
        return Err(PutError::Revoked);
    }
    let installed: Option<Option<String>> =
        sqlx::query_scalar("SELECT signed_by FROM desk_app_package WHERE app_id = ?").bind(id).fetch_optional(&mut *db).await?;
    if !replaces(installed.flatten().as_deref(), package.signed_by) {
        return Err(PutError::PublisherChanged);
    }
    // Trusted on first use, and for as long as one of its apps is installed.
    let publisher = id.split('.').next().unwrap_or_default();
    let keys: Vec<String> = sqlx::query_scalar(
        "SELECT publisher_key FROM desk_app_package WHERE publisher_key IS NOT NULL AND substr(app_id, 1, instr(app_id, '.') - 1) = ?",
    )
    .bind(publisher)
    .fetch_all(&mut *db)
    .await?;
    if !keys.iter().all(|key| same_publisher_key(Some(key), package.publisher_key)) {
        return Err(PutError::PublisherKeyChanged);
    }
    Ok(())
}

/// Whether [newer] is from the same publisher as [older] for keeping state
/// (settings and secrets) across an upgrade:
/// - both unsigned,
/// - identical community publisher key, or
/// - first-party to first-party (including one-way rotation from a retired
///   first-party key to an active first-party key).
///
/// Replacing an unsigned package with a signed one is treated as a different
/// publisher so unverified state is forgotten.
fn same_publisher(newer: Origin<'_>, older: Origin<'_>) -> bool {
    let same_first_party = match (older.signed_by, newer.signed_by) {
        (None, None) => true,
        (Some(old), Some(new)) => {
            old == new
                || (sbm_app_runtime::sign::is_installed_first_party_key(old)
                    && sbm_app_runtime::sign::is_first_party_key(new))
        }
        _ => false,
    };
    same_first_party && older.publisher_key == newer.publisher_key
}

/// Whether version [older] of [id] is worth keeping to go back to from [newer]:
/// one that may take its place again, so neither withdrawn nor signed by less.
fn goes_back(apps: &Apps, id: &str, newer: Origin<'_>, older: Origin<'_>) -> bool {
    replaces(newer.signed_by, older.signed_by)
        && same_publisher_key(newer.publisher_key, older.publisher_key)
        && apps.withdrawn(id, older.version, older.publisher_key).is_none()
}

struct StoredApp {
    app: Installed,
    /// Previous approved version replaced by this install, even when the old
    /// package is not eligible for rollback (e.g., trust upgrade or withdrawal fix).
    previous_approved_version: Option<String>,
    /// True when the exact same approved package sha256 was already installed.
    unchanged_approved: bool,
}

/// Stores [package] as [how] says, replacing an installed version: none when
/// the agent's own install finds the app declined. An admin's install takes
/// a decline back. Its files go to [blobs] first, the rows naming them after;
/// the decline is read in the transaction that writes, so an uninstall
/// beside it either comes first and wins or comes after.
async fn store(
    db: &sqlx::SqlitePool,
    apps: &Apps,
    blobs: &Arc<Blobs>,
    package: &Package,
    how: Install,
) -> Result<Option<StoredApp>, PutError> {
    let m = &package.manifest;
    let id = m.id();
    let writing = blobs.writing().await;
    let mut files = Vec::with_capacity(package.files.len());
    for (path, bytes) in &package.files {
        files.push((path, blobs.put(bytes).await?, bytes.len() as i64));
    }
    // Hold `revoking` across admission + commit so a concurrent revocation list
    // cannot sneak in between `admit()` and `tx.commit()`.
    let _revoking = apps.revoking.lock().await;
    // IMMEDIATE: it reads the row it replaces, then writes; a deferred
    // transaction upgrading to write beside another writer fails busy at once
    // (an agent starting, installing its own apps while it writes elsewhere).
    let mut tx = db.begin_with("BEGIN IMMEDIATE").await?;
    // Asked again where nothing can change under the answer: compiling took its
    // time, and another package of the publisher or a withdrawal may have come.
    if let Err(refusal) = admit(&mut tx, apps, &id, package.origin()).await {
        drop(tx);
        drop(_revoking);
        drop(writing);
        blobs.collect_soon(db);
        return Err(refusal);
    }
    let previous: Option<Replaced> = sqlx::query_as(
        "SELECT version, sha256, manifest, approved_permissions, agent_commands, signed_by, publisher_key, rolled_back_from, previous_approved_version FROM desk_app_package WHERE app_id = ?",
    )
    .bind(&id)
    .fetch_optional(&mut *tx)
    .await?;
    let declined: bool = sqlx::query_scalar("SELECT COUNT(*) > 0 FROM desk_app_declined WHERE app_id = ?").bind(&id).fetch_one(&mut *tx).await?;
    let agent_blocked = how == Install::Agent
        && (declined
            || previous.as_ref().is_some_and(|old| {
                !should_auto_upgrade_fields(
                    &old.version,
                    &old.sha256,
                    old.approved_permissions.is_some(),
                    old.signed_by.as_deref(),
                    old.rolled_back_from.as_deref(),
                    (&package.manifest, &package.sha256, package.signed_by),
                )
            }));
    if agent_blocked {
        drop(tx);
        drop(_revoking);
        drop(writing);
        // The files put above belong to nothing.
        blobs.collect_soon(db);
        return Ok(None);
    }
    if how != Install::Agent {
        sqlx::query("DELETE FROM desk_app_declined WHERE app_id = ?").bind(&id).execute(&mut *tx).await?;
    }
    // If this install introduces or pins a publisher key for this publisher,
    // drop any sibling apps' un-rollbackable previous entries (unsigned or other key).
    if let Some(ref pub_key) = package.publisher_key {
        let publisher = &m.publisher;
        sqlx::query(
            "DELETE FROM desk_app_previous WHERE app_id != ? \
             AND substr(app_id, 1, instr(app_id, '.') - 1) = ? \
             AND (publisher_key IS NULL OR publisher_key != ?)",
        )
        .bind(&id)
        .bind(publisher)
        .bind(pub_key)
        .execute(&mut *tx)
        .await?;
    }
    let unchanged_approved = previous
        .as_ref()
        .is_some_and(|old| old.sha256 == package.sha256 && old.approved_permissions.is_some());
    // Track the last approved version independently of `desk_app_previous`
    // rollback eligibility so approving a replacement after a withdrawal or
    // trust upgrade still emits `PluginUpdated`.
    let replaced_approved_version = match previous.as_ref() {
        Some(old) if old.sha256 == package.sha256 => old.previous_approved_version.clone(),
        Some(old) if old.approved_permissions.is_some() => Some(old.version.clone()),
        Some(old) => old.previous_approved_version.clone(),
        None => None,
    };
    // What ran until now is kept to go back to. One that never was approved is
    // not worth keeping: the version before it stays, where this package can go
    // back to that.
    if let Some(old) = &previous {
        let origin = Origin { version: &old.version, signed_by: old.signed_by.as_deref(), publisher_key: old.publisher_key.as_deref() };
        if !same_publisher(package.origin(), origin) {
            // What was set, a secret among it, was given to the other one.
            settings::forget(&mut tx, &id).await?;
            sqlx::query("UPDATE desk_app_package SET agent_commands = NULL WHERE app_id = ?").bind(&id).execute(&mut *tx).await?;
        } else {
            // If a setting changed between secret and non-secret in the new
            // version, remove stale rows from the opposite table immediately.
            settings::scrub_mismatched(&mut tx, &id, &m.settings).await?;
            if old.sha256 != package.sha256 {
                let retained = retain_agent_commands(&old.manifest, old.agent_commands.as_deref(), m);
                sqlx::query("UPDATE desk_app_package SET agent_commands = ? WHERE app_id = ?")
                    .bind(retained)
                    .bind(&id)
                    .execute(&mut *tx)
                    .await?;
            }
        }
        if old.sha256 == package.sha256 {
            // The same package again: what it replaced stays what it was.
        } else if old.approved_permissions.is_some() && goes_back(apps, &id, package.origin(), origin) {
            keep_previous(&mut tx, &id).await?;
        } else {
            drop_previous_unless_back(&mut tx, apps, &id, package.origin()).await?;
        }
    } else {
        // Fresh install (including after restoring a backup that carried old
        // `desk_app_setting` rows): reconcile stored settings against the new
        // manifest immediately so stale/secret-reclassified rows never linger.
        settings::scrub_mismatched(&mut tx, &id, &m.settings).await?;
    }
    let kept = match how {
        Install::Upload => previous.filter(|old| old.sha256 == package.sha256).and_then(|old| old.approved_permissions),
        Install::Approved | Install::Agent => Some(serde_json::to_string(&m.permissions)?),
    };
    // Keep the lifecycle predecessor on the row only while approval is pending.
    let pending_previous_approved = if kept.is_none() { replaced_approved_version.clone() } else { None };
    let manifest_json = serde_json::to_string(m)?;
    let now = chrono::Utc::now().to_rfc3339();
    sqlx::query("DELETE FROM desk_app_file WHERE app_id = ?").bind(&id).execute(&mut *tx).await?;
    sqlx::query(
        "INSERT INTO desk_app_package (app_id, version, manifest, sha256, approved_permissions, installed_at, approved_at, signed_by, publisher_key, previous_approved_version) \
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(app_id) DO UPDATE SET version = excluded.version, signed_by = excluded.signed_by, \
         publisher_key = excluded.publisher_key, \
         rolled_back_from = CASE WHEN sha256 = excluded.sha256 THEN rolled_back_from END, \
         previous_approved_version = excluded.previous_approved_version, \
         manifest = excluded.manifest, sha256 = excluded.sha256, approved_permissions = excluded.approved_permissions, \
         installed_at = excluded.installed_at, \
         approved_at = CASE WHEN excluded.approved_permissions IS NULL THEN NULL WHEN ? THEN excluded.approved_at ELSE desk_app_package.approved_at END",
    )
    .bind(&id)
    .bind(&m.version)
    .bind(manifest_json)
    .bind(&package.sha256)
    .bind(&kept)
    .bind(&now)
    .bind(kept.as_ref().map(|_| now.clone()))
    .bind(package.signed_by)
    .bind(&package.publisher_key)
    .bind(&pending_previous_approved)
    // Approved now, rather than an approval kept from before.
    .bind(how != Install::Upload)
    .execute(&mut *tx)
    .await?;
    for (path, sha, size) in &files {
        sqlx::query("INSERT INTO desk_app_file (app_id, path, sha256, size) VALUES (?, ?, ?, ?)")
            .bind(&id)
            .bind(path)
            .bind(sha)
            .bind(size)
            .execute(&mut *tx)
            .await?;
    }
    let stored = load_on(&mut *tx, &id)
        .await?
        .ok_or_else(|| PutError::Internal(format!("stored app {id} could not be reloaded")))?;
    let previous_approved_version = replaced_approved_version.or_else(|| stored.previous_version.clone());
    tx.commit().await?;
    drop(_revoking);
    drop(writing);
    // The files of the version it replaced.
    blobs.collect_soon(db);
    Ok(Some(StoredApp {
        app: stored,
        previous_approved_version,
        unchanged_approved,
    }))
}

/// Drops the version kept to go back to when [newer] cannot go back to it.
async fn drop_previous_unless_back(tx: &mut sqlx::SqliteConnection, apps: &Apps, id: &str, newer: Origin<'_>) -> sqlx::Result<()> {
    let kept: Option<(String, Option<String>, Option<String>)> =
        sqlx::query_as("SELECT version, signed_by, publisher_key FROM desk_app_previous WHERE app_id = ?").bind(id).fetch_optional(&mut *tx).await?;
    if let Some((version, signed_by, key)) = kept
        && !goes_back(apps, id, newer, Origin { version: &version, signed_by: signed_by.as_deref(), publisher_key: key.as_deref() })
    {
        sqlx::query("DELETE FROM desk_app_previous WHERE app_id = ?").bind(id).execute(&mut *tx).await?;
    }
    Ok(())
}

/// Copies [id]'s package as it is into `desk_app_previous`, in place of the one
/// there.
async fn keep_previous(tx: &mut sqlx::SqliteConnection, id: &str) -> sqlx::Result<()> {
    for sql in [
        "DELETE FROM desk_app_previous WHERE app_id = ?",
        "INSERT INTO desk_app_previous (app_id, version, manifest, sha256, approved_permissions, installed_at, approved_at, signed_by, publisher_key) \
         SELECT app_id, version, manifest, sha256, approved_permissions, installed_at, approved_at, signed_by, publisher_key \
         FROM desk_app_package WHERE app_id = ?",
        "INSERT INTO desk_app_previous_file (app_id, path, sha256, size) \
         SELECT app_id, path, sha256, size FROM desk_app_file WHERE app_id = ?",
    ] {
        sqlx::query(sql).bind(id).execute(&mut *tx).await?;
    }
    Ok(())
}

type RollbackOutcome = (Installed, Option<String>, Option<String>);

/// Puts [id]'s previous package back with what was approved for it, and keeps
/// the one it replaces in its place, when that can be gone back to; none when
/// there is no previous package. Held to all an install of it now would be.
async fn roll_back(
    state: &AppState,
    id: &str,
    expected_version: Option<&str>,
) -> Result<Option<RollbackOutcome>, PutError> {
    let db = &state.db;
    let apps = &state.apps;
    let blobs = &state.blobs;

    for _attempt in 0..2 {
        // Pre-compile `backend.wasm` before acquiring `blobs.writing()` /
        // `revoking` / `BEGIN IMMEDIATE` so an incompatible Wasm component or
        // missing blob never mutates the DB.
        let pre_row: Option<(String, String, String)> = sqlx::query_as(
            "SELECT p.version, p.manifest, f.sha256 FROM desk_app_previous p \
             JOIN desk_app_previous_file f ON f.app_id = p.app_id AND f.path = 'backend.wasm' \
             WHERE p.app_id = ?",
        )
        .bind(id)
        .fetch_optional(db)
        .await?;
        let pre_checked = match pre_row {
            Some((ver, _, _)) if expected_version.is_some_and(|want| ver != want) => {
                return Err(PutError::VersionChanged);
            }
            Some((_, manifest_json, wasm_sha)) => Some((manifest_json, wasm_sha)),
            None => None,
        };
        let mut pre_compiled_sha: Option<String> = None;
        if let Some((ref manifest_json, ref wasm_sha)) = pre_checked {
            let asked: Manifest = serde_json::from_str(manifest_json)?;
            let blobs_c = blobs.clone();
            let sha_c = wasm_sha.clone();
            let backend = apps
                .backend(id, wasm_sha, move || blobs_c.read_blocking(&sha_c).ok().flatten())
                .await
                .map_err(|e| PutError::InvalidBackend(e.to_string()))?;
            pre_compiled_sha = Some(wasm_sha.clone());
            let missing = backend.missing_permissions(&asked.permissions);
            if !missing.is_empty() {
                forget_if_unused(state, id, wasm_sha).await;
                return Err(PutError::InvalidBackend(format!(
                    "missing permissions required by component imports: {}",
                    missing.join(", ")
                )));
            }
        }

        let tx_res: Result<Option<RollbackOutcome>, Option<PutError>> = async {
            // Lock ordering matches `store`: `blobs.writing()` before `apps.revoking`
            // before `BEGIN IMMEDIATE`, avoiding any deadlock with `blobs.collect()`.
            let _writing = blobs.writing().await;
            let _revoking = apps.revoking.lock().await;
            let mut tx = db.begin_with("BEGIN IMMEDIATE").await.map_err(|e| Some(PutError::from(e)))?;
            type Previous = (String, String, String, String, String, Option<String>, Option<String>, Option<String>);
            let previous: Option<Previous> = sqlx::query_as(
                "SELECT version, manifest, sha256, approved_permissions, installed_at, approved_at, signed_by, publisher_key FROM desk_app_previous WHERE app_id = ?",
            )
            .bind(id)
            .fetch_optional(&mut *tx)
            .await
            .map_err(|e| Some(PutError::from(e)))?;
            let Some((version, manifest, sha256, approved, installed_at, approved_at, signed_by, publisher_key)) = previous else {
                return Ok(None);
            };
            if expected_version.is_some_and(|want| version != want) {
                return Err(Some(PutError::VersionChanged));
            }
            let files: Vec<(String, String, i64)> = sqlx::query_as("SELECT path, sha256, size FROM desk_app_previous_file WHERE app_id = ?")
                .bind(id)
                .fetch_all(&mut *tx)
                .await
                .map_err(|e| Some(PutError::from(e)))?;
            let after_backend = files
                .iter()
                .find(|(path, _, _)| path == "backend.wasm")
                .map(|(_, sha, _)| sha.clone());
            let current_wasm = after_backend.as_ref().map(|sha| (manifest.clone(), sha.clone()));
            if current_wasm != pre_checked {
                // Concurrent update changed `desk_app_previous` between pre-compile and commit.
                return Err(None);
            }
            let target = Origin { version: &version, signed_by: signed_by.as_deref(), publisher_key: publisher_key.as_deref() };
            admit(&mut tx, apps, id, target).await.map_err(Some)?;
            let asked: Manifest = serde_json::from_str(&manifest).map_err(|e| Some(PutError::from(e)))?;
            // The agent may have been updated since: a manifest says which it is for.
            check_manifest(&asked, signed_by.as_deref().is_some_and(crate::apps::sign::is_first_party_key))
                .map_err(|e| Some(PutError::Manifest(e)))?;
            let blob_checks: Vec<(String, Option<std::path::PathBuf>)> = files
                .iter()
                .map(|(path, sha, _)| (path.clone(), blobs.path(sha)))
                .collect();
            let missing_path = tokio::task::spawn_blocking(move || {
                blob_checks
                    .into_iter()
                    .find(|(_, p)| !p.as_ref().is_some_and(|path| path.is_file()))
                    .map(|(path, _)| path)
            })
            .await
            .map_err(|e| Some(PutError::Internal(e.to_string())))?;
            if let Some(path) = missing_path {
                return Err(Some(PutError::Internal(format!("rollback blob missing for {id}/{path}"))));
            }
            let before_backend: Option<String> =
                sqlx::query_scalar("SELECT sha256 FROM desk_app_file WHERE app_id = ? AND path = 'backend.wasm'")
                    .bind(id)
                    .fetch_optional(&mut *tx)
                    .await
                    .map_err(|e| Some(PutError::from(e)))?;
            let (current, was_approved, current_signer, current_key, current_manifest, current_agent_commands): (
                String,
                bool,
                Option<String>,
                Option<String>,
                String,
                Option<String>,
            ) = sqlx::query_as(
                "SELECT version, approved_permissions IS NOT NULL, signed_by, publisher_key, manifest, agent_commands FROM desk_app_package WHERE app_id = ?",
            )
            .bind(id)
            .fetch_one(&mut *tx)
            .await
            .map_err(|e| Some(PutError::from(e)))?;
            let replaced = Origin { version: &current, signed_by: current_signer.as_deref(), publisher_key: current_key.as_deref() };
            if was_approved && goes_back(apps, id, target, replaced) {
                keep_previous(&mut tx, id).await.map_err(|e| Some(PutError::from(e)))?;
            } else {
                sqlx::query("DELETE FROM desk_app_previous WHERE app_id = ?")
                    .bind(id)
                    .execute(&mut *tx)
                    .await
                    .map_err(|e| Some(PutError::from(e)))?;
            }
            sqlx::query("DELETE FROM desk_app_file WHERE app_id = ?")
                .bind(id)
                .execute(&mut *tx)
                .await
                .map_err(|e| Some(PutError::from(e)))?;
            sqlx::query(
                "UPDATE desk_app_package SET version = ?, manifest = ?, sha256 = ?, approved_permissions = ?, installed_at = ?, \
                 approved_at = ?, signed_by = ?, publisher_key = ?, rolled_back_from = ?, previous_approved_version = NULL WHERE app_id = ?",
            )
            .bind(&version)
            .bind(manifest)
            .bind(sha256)
            .bind(approved)
            .bind(installed_at)
            .bind(approved_at)
            .bind(&signed_by)
            .bind(&publisher_key)
            .bind(&current)
            .bind(id)
            .execute(&mut *tx)
            .await
            .map_err(|e| Some(PutError::from(e)))?;
            for (path, sha, size) in files {
                sqlx::query("INSERT INTO desk_app_file (app_id, path, sha256, size) VALUES (?, ?, ?, ?)")
                    .bind(id)
                    .bind(path)
                    .bind(sha)
                    .bind(size)
                    .execute(&mut *tx)
                    .await
                    .map_err(|e| Some(PutError::from(e)))?;
            }
            let restored = load_on(&mut *tx, id)
                .await
                .map_err(|e| Some(PutError::from(e)))?
                .ok_or_else(|| Some(PutError::Internal(format!("rolled back app {id} could not be reloaded"))))?;
            settings::scrub_mismatched(&mut tx, id, &restored.manifest.settings)
                .await
                .map_err(|e| Some(PutError::from(e)))?;
            let retained_agent =
                retain_agent_commands(&current_manifest, current_agent_commands.as_deref(), &restored.manifest);
            sqlx::query("UPDATE desk_app_package SET agent_commands = ? WHERE app_id = ?")
                .bind(&retained_agent)
                .bind(id)
                .execute(&mut *tx)
                .await
                .map_err(|e| Some(PutError::from(e)))?;
            let restored = load_on(&mut *tx, id)
                .await
                .map_err(|e| Some(PutError::from(e)))?
                .ok_or_else(|| Some(PutError::Internal(format!("rolled back app {id} could not be reloaded"))))?;
            tx.commit().await.map_err(|e| Some(PutError::from(e)))?;
            Ok(Some((restored, before_backend, after_backend)))
        }
        .await;

        match tx_res {
            Ok(Some(res)) => return Ok(Some(res)),
            Ok(None) => {
                if let Some(sha) = pre_compiled_sha {
                    forget_if_unused(state, id, &sha).await;
                }
                return Ok(None);
            }
            Err(Some(e)) => {
                if let Some(sha) = pre_compiled_sha {
                    forget_if_unused(state, id, &sha).await;
                }
                return Err(e);
            }
            Err(None) => {
                if let Some(sha) = pre_compiled_sha {
                    forget_if_unused(state, id, &sha).await;
                }
            }
        }
    }
    Err(PutError::Internal(format!("rollback target for {id} changed concurrently")))
}

// -----------------------------------------------------------------------------
// Handlers
// -----------------------------------------------------------------------------


/// The digest of [id]'s `backend.wasm`, whose compiled copy goes when the
/// package does.
async fn backend_sha(db: &sqlx::SqlitePool, id: &str) -> Option<String> {
    sqlx::query_scalar("SELECT sha256 FROM desk_app_file WHERE app_id = ? AND path = 'backend.wasm'").bind(id).fetch_optional(db).await.ok().flatten()
}

fn not_found() -> HttpResponse {
    HttpResponse::NotFound().json(&refused("notFound"))
}

use super::admin::audit;

pub async fn list(req: HttpRequest, state: Arc<AppState>) -> Result<HttpResponse, WebError> {
    require!(authz::jwt_caller(&req, &state).await);
    let rows = sqlx::query_as::<_, Row>(select!("ORDER BY app_id")).fetch_all(&state.db).await;
    match rows {
        Ok(rows) => {
            let apps: Vec<Installed> = rows
                .into_iter()
                .filter_map(installed)
                .map(|app| Installed { stopped: state.apps.stopped(&app.id), revoked: state.apps.revoked(&app.id), ..app })
                .collect();
            Ok(HttpResponse::Ok().json(&serde_json::json!({ "apps": apps })))
        }
        Err(e) => Ok(super::respond::internal(&e)),
    }
}

pub async fn install(
    req: HttpRequest,
    body: Body<Max<MAX_PACKAGE_BYTES>>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    require!(authz::acting_caller(&req, &state).await);
    let body = body.into_inner();
    // Inflating and checking takes a while: off the worker.
    let package = match tokio::task::spawn_blocking(move || read_package(&body)).await {
        Ok(Ok(p)) => p,
        Ok(Err(refusal)) => {
            let status = if refusal.error == "tooLarge" {
                StatusCode::PAYLOAD_TOO_LARGE
            } else {
                StatusCode::BAD_REQUEST
            };
            return Ok(HttpResponse::builder(status).json(&refusal));
        }
        Err(_) => return Ok(HttpResponse::InternalServerError().json(&refused("internal"))),
    };
    install_package(&req, &state, package, Install::Upload).await
}

/// Why a package was not stored.
enum PutError {
    /// An app its publisher signed is replaced only by a package with the
    /// same signature.
    PublisherChanged,
    /// The publisher's installed apps are signed with another key.
    PublisherKeyChanged,
    /// ServerBox withdrew this version.
    Revoked,
    /// Retained rollback version changed since the caller confirmed.
    VersionChanged,
    /// Its manifest is not for this agent (one kept from before an update of
    /// the agent, put back).
    Manifest(Refusal),
    InvalidBackend(String),
    Internal(String),
}

macro_rules! internal {
    ($($error:ty),+) => {
        $(impl From<$error> for PutError {
            fn from(e: $error) -> Self {
                Self::Internal(format!("{e:#}"))
            }
        })+
    };
}
internal!(sqlx::Error, std::io::Error, serde_json::Error);

/// The answer to a package that was not stored.
fn put_refused(e: PutError) -> HttpResponse {
    match e {
        PutError::PublisherChanged => HttpResponse::Conflict().json(&refused("publisherChanged")),
        PutError::PublisherKeyChanged => HttpResponse::Conflict().json(&refused("publisherKeyChanged")),
        PutError::Revoked => HttpResponse::Forbidden().json(&refused("appRevoked")),
        PutError::VersionChanged => HttpResponse::Conflict().json(&refused("versionChanged")),
        PutError::Manifest(refusal) => HttpResponse::Conflict().json(&refusal),
        PutError::InvalidBackend(e) => {
            tracing::info!("app backend refused: {e}");
            HttpResponse::BadRequest().json(&serde_json::json!({ "error": "invalidBackend", "detail": e.chars().take(300).collect::<String>() }))
        }
        PutError::Internal(e) => super::respond::internal(&e),
    }
}

/// Takes in the official catalog's list of withdrawn packages, as last read, and
/// holds the installed apps to it.
pub async fn apply_revocations(state: &AppState) {
    let _one = state.apps.revoking.lock().await;
    let read = std::mem::take(&mut *state.stacks.catalog.desk.revocations.locked());
    for raw in read {
        match Revocations::read(&raw) {
            Ok(list) => {
                let apps = state.apps.clone();
                let res = tokio::task::spawn_blocking(move || apps.set_revocations(list)).await;
                match res {
                    Ok(Ok(())) => {}
                    Ok(Err(e)) => tracing::error!("app revocations: {e}"),
                    Err(e) => tracing::error!("app revocations task failed: {e}"),
                }
            }
            Err(e) => tracing::warn!("app revocations refused: {e}"),
        }
    }
    if let Err(e) = hold_to_revocations(state).await {
        tracing::warn!("app revocations: {e}");
    }
}

/// Ends what ServerBox withdrew of the installed apps, drops what it withdrew of
/// the versions kept to go back to, and tells the owner of each app once.
///
/// Run after every change of the installed apps, and one at a time: the last
/// one reads what every change before it wrote.
pub async fn check_revoked(state: &AppState) {
    let _one = state.apps.revoking.lock().await;
    if let Err(e) = hold_to_revocations(state).await {
        tracing::warn!("app revocations: {e}");
    }
}

async fn hold_to_revocations(state: &AppState) -> sqlx::Result<()> {
    let kept: Vec<(String, String, Option<String>, String)> =
        sqlx::query_as("SELECT app_id, version, publisher_key, sha256 FROM desk_app_previous")
            .fetch_all(&state.db)
            .await?;
    for (app, version, key, sha256) in kept {
        if state.apps.withdrawn(&app, &version, key.as_deref()).is_none() {
            continue;
        }
        sqlx::query("DELETE FROM desk_app_previous WHERE app_id = ? AND version = ? AND sha256 = ?")
            .bind(&app)
            .bind(&version)
            .bind(&sha256)
            .execute(&state.db)
            .await?;
        state.blobs.collect_soon(&state.db);
        state.desk.send(DeskEvent::Apps);
    }

    type Row = (String, String, Option<String>, String, Option<String>);
    let rows: Vec<Row> =
        sqlx::query_as("SELECT app_id, version, publisher_key, sha256, revoked_told FROM desk_app_package").fetch_all(&state.db).await?;
    let installed: Vec<_> = rows.iter().map(|(id, version, key, ..)| (id.clone(), version.clone(), key.clone())).collect();
    let revoked = state.apps.check_revoked(&installed);
    for (app, _, _, sha256, told) in rows {
        let Some(reason) = revoked.get(&app) else {
            if told.is_some() {
                sqlx::query("UPDATE desk_app_package SET revoked_told = NULL WHERE app_id = ? AND sha256 = ?")
                    .bind(&app)
                    .bind(&sha256)
                    .execute(&state.db)
                    .await?;
                state.desk.send(DeskEvent::Apps);
            }
            continue;
        };
        if told.as_ref() == Some(&sha256) {
            continue;
        }
        tracing::warn!(%app, "app withdrawn by ServerBox, stopped");
        let text = sbm_app_runtime::package::localized_text(reason, "en").unwrap_or_default();
        let params = serde_json::json!({ "app": app, "reason": reason });
        let source = Source::App(app.clone());
        let subject = format!("{app} was blocked");
        match state.desk.notify(&state.db, Level::Critical, source, &subject, &text, Some(("app.revoked", &params))).await {
            Ok(_) => {
                sqlx::query("UPDATE desk_app_package SET revoked_told = sha256 WHERE app_id = ? AND sha256 = ?")
                    .bind(&app)
                    .bind(&sha256)
                    .execute(&state.db)
                    .await?;
            }
            Err(e) => tracing::warn!(%app, "app revoked notice: {e}"),
        }
        state.desk.send(DeskEvent::Apps);
    }
    Ok(())
}

/// [app]'s code or grant is another than before: what the old one published
/// without the permission it now lacks, and what it had running, goes. [backend]
/// is the old backend's digest, when it is another.
async fn replaced(state: &AppState, app: &Installed, backend: Option<String>) -> u64 {
    check_revoked(state).await;
    if let Some(sha) = backend {
        forget_if_unused(state, &app.id, &sha).await;
    }
    if !app.approved_permissions.as_deref().is_some_and(|p| p.iter().any(|x| x == "metrics")) {
        state.apps.remove_plugin_metrics(&app.id);
        if let Err(e) = state.apps.stores.delete_metric_series(&app.id).await {
            tracing::warn!(app = %app.id, "purge revoked metric series failed: {e:?}");
        }
    }
    let epoch = state.apps.remove_plugin_probes(&app.id);
    // Stop any running job from the replaced package version so an
    // unapproved or downgraded package never leaves old root/shell jobs
    // running or blocking the single per-app job slot.
    if let Some(job) = state.apps.end_jobs(&app.id) {
        for _ in 0..20 {
            if !job.job.running() {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
    }
    epoch
}

/// Tells [app] of its own [event], detached, pinned to [epoch] so a replacement
/// landing before the task polls cannot receive it.
pub(super) fn tell_own(state: &Arc<AppState>, app: &str, event: HookEvent, epoch: u64) {
    let (state, app) = (state.clone(), app.to_string());
    tokio::spawn(async move { hooks::tell_at_epoch(&state, &event, &app, epoch).await });
}

/// Tells [app], approved just now, that it runs: for the first time, or in place
/// of [previous_version].
fn tell_running(state: &Arc<AppState>, app: &Installed, previous_version: Option<String>, epoch: u64) {
    let change = VersionChange { previous: previous_version, version: app.version.clone() };
    let event = if change.previous.is_some() { HookEvent::PluginUpdated(change) } else { HookEvent::PluginEnabled(change) };
    tell_own(state, &app.id, event, epoch);
}

/// Stores [package] as [how] says (`store`); none when the agent's own
/// install finds the app declined.
async fn put(state: &AppState, package: &Package, how: Install) -> Result<Option<(StoredApp, u64)>, PutError> {
    // Before compiling it, which is most of the work; `store` asks again.
    {
        let mut db = state.db.acquire().await?;
        admit(&mut db, &state.apps, &package.manifest.id(), package.origin()).await?;
    }
    let app_id = package.manifest.id();
    let before = backend_sha(&state.db, &app_id).await;
    // Compiled now (and kept once stored): a backend that is not a component of the
    // agent's world is refused here rather than at its first call.
    if let (Some(sha), Some(bytes)) = (backend_sha_of(package), package.files.get("backend.wasm").cloned()) {
        match state.apps.backend(&app_id, &sha, move || Some(bytes)).await {
            Err(e) => return Err(PutError::InvalidBackend(e.to_string())),
            Ok(backend) => {
                let missing = backend.missing_permissions(&package.manifest.permissions);
                let no_ui = !package.files.contains_key("ui/index.html") && !backend.has_native_ui();
                let unanswered = backend.check_exports(&package.manifest);
                if !missing.is_empty() || no_ui || unanswered.is_err() {
                    if before.as_deref() != Some(sha.as_str()) {
                        forget_if_unused(state, &app_id, &sha).await;
                    }
                    if !missing.is_empty() {
                        return Err(PutError::InvalidBackend(format!(
                            "missing permissions required by component imports: {}",
                            missing.join(", ")
                        )));
                    }
                    unanswered.map_err(PutError::InvalidBackend)?;
                    return Err(PutError::InvalidBackend(
                        "no ui/index.html and no exported sbm:app/ui".into(),
                    ));
                }
            }
        }
    }
    match store(&state.db, &state.apps, &state.blobs, package, how).await {
        Ok(Some(stored)) => {
            if before.is_none() {
                // Clear any leftover store dir from a prior crashed uninstall so a
                // fresh install under the same id always starts clean.
                state.apps.remove_plugin_store(&stored.app.id).await;
            }
            let epoch = replaced(
                state,
                &stored.app,
                before.filter(|sha| backend_sha_of(package).as_deref() != Some(sha)),
            )
            .await;
            Ok(Some((stored, epoch)))
        }
        Ok(None) => {
            if let Some(sha) = backend_sha_of(package).filter(|sha| before.as_deref() != Some(sha)) {
                forget_if_unused(state, &app_id, &sha).await;
            }
            Ok(None)
        }
        Err(e) => {
            // Not stored: drop its compiled backend only if no other app references it.
            if let Some(sha) = backend_sha_of(package).filter(|sha| before.as_deref() != Some(sha)) {
                forget_if_unused(state, &app_id, &sha).await;
            }
            Err(e)
        }
    }
}

/// Stores [package] as the admin's [how] (an upload waits for approval);
/// an app the admin had uninstalled is no longer declined.
async fn install_package(req: &HttpRequest, state: &Arc<AppState>, package: Package, how: Install) -> Result<HttpResponse, WebError> {
    match put(state, &package, how).await {
        Ok(Some((stored, epoch))) => {
            let StoredApp { app, previous_approved_version, unchanged_approved } = stored;
            if app.approved_permissions.is_some() && !unchanged_approved {
                tell_running(state, &app, previous_approved_version, epoch);
            }
            let verb = if how == Install::Approved { "install approved" } else { "install" };
            audit(req, state, Action::Write, format!("app {verb} {} {} {}", app.id, app.version, package.sha256)).await;
            state.desk.send(DeskEvent::Apps);
            Ok(HttpResponse::Ok().json(&app))
        }
        Ok(None) => Ok(super::respond::internal(&"an admin install was refused as declined")),
        Err(e) => Ok(put_refused(e)),
    }
}

/// Grants [app] exactly what its manifest asks for, if it is still the
/// unapproved package [app] names: false when it was already approved or
/// replaced meanwhile.
async fn grant(db: &sqlx::SqlitePool, app: &Installed) -> Result<bool, sqlx::Error> {
    let done = sqlx::query(
        "UPDATE desk_app_package SET approved_permissions = ?, approved_at = ?, previous_approved_version = NULL \
         WHERE app_id = ? AND sha256 = ? AND approved_permissions IS NULL",
    )
        .bind(serde_json::to_string(&app.manifest.permissions).unwrap_or_default())
        .bind(chrono::Utc::now().to_rfc3339())
        .bind(&app.id)
        .bind(&app.sha256)
        .execute(db)
        .await?;
    Ok(done.rows_affected() == 1)
}

/// Whether [a] is a later version than [b] (both semver; otherwise not).
fn later(a: &str, b: &str) -> bool {
    matches!((semver::Version::parse(a), semver::Version::parse(b)), (Ok(a), Ok(b)) if a > b)
}

/// Whether an offered package is a first-party app that Monitor installs and
/// updates automatically (respecting explicit admin uninstall in
/// `desk_app_declined`): any package signed with a trusted first-party key
/// (`serverbox-plugin-mldsa87-2026`), whether shipped embedded or fetched from a store.
fn is_first_party_auto_install(offered: &crate::apps::catalog::Offered) -> bool {
    offered.package.signed_by.is_some()
}

/// Whether an already-installed app should be auto-upgraded to [package].
///
/// - Packages awaiting admin approval (`approved_permissions.is_none()`) are
///   left for the admin to approve or remove.
/// - Same trust class or one-way trust upgrade (`unsigned -> signed`, or
///   retired first-party key -> active first-party key) is permitted;
///   downgrading from signed to unsigned or switching keys is rejected.
fn should_auto_upgrade(installed: &Installed, package: &Listing) -> bool {
    should_auto_upgrade_fields(
        &installed.version,
        &installed.sha256,
        installed.approved_permissions.is_some(),
        installed.signed_by.as_deref(),
        installed.rolled_back_from.as_deref(),
        (&package.manifest, &package.sha256, package.signed_by),
    )
}

fn should_auto_upgrade_fields(
    installed_version: &str,
    installed_sha256: &str,
    is_approved: bool,
    installed_signed_by: Option<&str>,
    rolled_back_from: Option<&str>,
    (manifest, sha256, signed_by): (&Manifest, &str, Option<&str>),
) -> bool {
    if !is_approved {
        return false;
    }
    if !crate::apps::catalog::replaces(installed_signed_by, signed_by) {
        return false;
    }
    if installed_sha256 == sha256 || rolled_back_from == Some(manifest.version.as_str()) {
        return false;
    }
    let trust_upgrade = (installed_signed_by.is_none()
        || installed_signed_by.is_some_and(crate::apps::sign::is_retired_first_party_key))
        && signed_by.is_some_and(crate::apps::sign::is_first_party_key);
    let same_version = match (
        semver::Version::parse(&manifest.version),
        semver::Version::parse(installed_version),
    ) {
        (Ok(a), Ok(b)) => a == b,
        _ => manifest.version == installed_version,
    };
    later(&manifest.version, installed_version) || (trust_upgrade && same_version)
}

/// Selects the first-party auto-install candidate for [id], falling back to
/// the bundled package when `catalog.resolve` picks an extra-source offer.
fn select_first_party_offer(
    catalog: &DeskCatalog,
    id: &str,
    installed_signer: Option<&str>,
    extra_sources: &HashSet<String>,
) -> Option<Arc<Offered>> {
    match catalog.resolve(id, installed_signer) {
        Some(o) if o.repo.as_deref().is_some_and(|r| extra_sources.contains(r)) => {
            catalog.bundled(id).filter(|b| replaces(installed_signer, b.package.signed_by))
        }
        other => other,
    }
}

/// [offered] whole, off the async workers: it is inflated and its signature
/// checked again.
async fn unpacked(offered: Arc<Offered>) -> Result<Package, Refusal> {
    tokio::task::spawn_blocking(move || offered.unpack()).await.unwrap_or_else(|e| {
        tracing::error!("unpacking an app: {e}");
        Err(refused("internal"))
    })
}

fn unpack_error_response(e: &Refusal) -> HttpResponse {
    if e.error == "internal" {
        HttpResponse::InternalServerError().json(e)
    } else {
        HttpResponse::BadRequest().json(e)
    }
}

/// The desk apps the agent ships signed with a first-party key (and the
/// store's later first-party versions of them) are installed and approved on
/// their own on the systems they are for, and kept at the latest version. One
/// the admin removed (`desk_app_declined`) stays removed until installed again;
/// an installed app of another signature, or a later version, is left alone.
/// Run at start and after the catalog is read.
pub async fn keep_first_party(state: &Arc<AppState>) {
    let _one = state.apps.first_party.lock().await;
    apply_revocations(state).await;
    let systems = super::machine::systems();
    let catalog = &state.stacks.catalog.desk;
    for id in catalog.ids() {
        let installed = match load(&state.db, &id).await {
            Ok(i) => i,
            Err(e) => {
                tracing::warn!("desk app {id}: {e}");
                continue;
            }
        };
        let installed_signer = installed.as_ref().and_then(|i| i.signed_by.as_deref());
        // Hold `extra_sources_lock` across the snapshot + `resolve` so a
        // concurrent source add cannot slip an extra-source offer past the
        // exclusion, while `last_extra_plugin_catalog_urls` covers recently
        // removed sources until `prune_repos` deletes them from `desk`.
        let offered = {
            let _extra_guard = state.stacks.catalog.lock_extra_sources().await;
            let extra_sources: HashSet<String> = state
                .stacks
                .catalog
                .extra_plugin_catalog_urls()
                .into_iter()
                .chain(state.stacks.catalog.last_extra_plugin_catalog_urls())
                .collect();
            select_first_party_offer(catalog, &id, installed_signer, &extra_sources)
        };
        let Some(offered) = offered else {
            continue;
        };
        if !is_first_party_auto_install(&offered) {
            continue;
        }
        let package = &offered.package;
        if !package.manifest.for_os(systems) {
            continue;
        }
        let wanted = match &installed {
            None => true,
            Some(i) => should_auto_upgrade(i, package),
        };
        if !wanted {
            continue;
        }
        let package = match unpacked(offered).await {
            Ok(p) => p,
            Err(e) => {
                tracing::error!("desk app {id}: {}", e.error);
                continue;
            }
        };
        match put(state, &package, Install::Agent).await {
            Ok(Some((stored, epoch))) => {
                let StoredApp { app, previous_approved_version, unchanged_approved } = stored;
                tracing::info!("desk app {id} {} installed", app.version);
                if !unchanged_approved {
                    tell_running(state, &app, previous_approved_version, epoch);
                }
                state.desk.send(DeskEvent::Apps);
                Event::new(Kind::Admin, Action::Write, Outcome::Ok)
                    .detail(format!("app preinstall {id} {} {}", app.version, app.sha256))
                    .record(&state.db)
                    .await;
            }
            // Uninstalled by the admin.
            Ok(None)
            | Err(
                PutError::PublisherChanged
                | PutError::PublisherKeyChanged
                | PutError::Revoked
                | PutError::VersionChanged
                | PutError::Manifest(_),
            ) => {}
            Err(PutError::InvalidBackend(e) | PutError::Internal(e)) => tracing::error!("desk app {id}: {e}"),
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Approval {
    /// The package the operator looked at.
    sha256: String,
    permissions: Vec<String>,
    current_password: Option<String>,
}

/// One package of the agent's catalog (`apps::catalog`).
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct OfferedView<'a> {
    id: String,
    version: &'a str,
    sha256: &'a str,
    size: usize,
    manifest: &'a Manifest,
    signed_by: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    publisher_key: Option<&'a str>,
    source: crate::apps::catalog::Source,
    repo: Option<&'a str>,
}

const MAX_EXTRA_CATALOG_SOURCES: i64 = 20;
const MAX_CATALOG_SOURCE_URL_BYTES: usize = 2048;

#[derive(Debug, Clone, Serialize, sqlx::FromRow)]
#[serde(rename_all = "camelCase")]
pub struct CatalogSourceRow {
    pub url: String,
    pub created_at: String,
}

pub async fn load_extra_catalog_sources(db: &sqlx::SqlitePool) -> Result<Vec<CatalogSourceRow>, sqlx::Error> {
    sqlx::query_as::<_, CatalogSourceRow>(
        "SELECT url, created_at FROM plugin_catalog_source ORDER BY created_at, url",
    )
    .fetch_all(db)
    .await
}

fn canonical_url(raw: &str) -> Option<String> {
    fl_theme::repo::https_url(raw).ok().map(|u| u.to_string())
}

fn validate_catalog_source_url(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > MAX_CATALOG_SOURCE_URL_BYTES {
        return None;
    }
    let url = fl_theme::repo::https_url(trimmed).ok()?;
    if url.query().is_some() {
        return None;
    }
    let normalized = url.to_string();
    (normalized.len() <= MAX_CATALOG_SOURCE_URL_BYTES).then_some(normalized)
}

fn is_official_catalog_url(official: &[String], candidate: &str) -> bool {
    let candidate_norm = canonical_url(candidate);
    official.iter().any(|u| u == candidate || canonical_url(u) == candidate_norm)
}

async fn catalog_sources_response(state: &AppState) -> Result<HttpResponse, sqlx::Error> {
    let sources = load_extra_catalog_sources(&state.db).await?;
    let official = state.stacks.catalog.plugin_catalog_urls();
    Ok(HttpResponse::Ok().json(&serde_json::json!({
        "official": official,
        "sources": sources,
    })))
}

/// Reloads persisted third-party catalog sources into memory under
/// `extra_sources_lock`. Returns whether the in-memory list changed.
pub(crate) async fn reconcile_extra_catalog_sources(state: &AppState) -> Result<bool, sqlx::Error> {
    let _guard = state.stacks.catalog.lock_extra_sources().await;
    let sources = load_extra_catalog_sources(&state.db).await?;
    Ok(state
        .stacks
        .catalog
        .set_extra_plugin_catalog_urls(sources.into_iter().map(|s| s.url).collect()))
}

fn spawn_catalog_refresh(state: &Arc<AppState>) {
    let st = state.clone();
    tokio::spawn(async move {
        st.stacks.catalog.refresh(true).await;
        keep_first_party(&st).await;
    });
}

/// `GET /apps/catalog/sources`: returns the official catalog mirror chain and
/// admin-configured third-party catalog sources.
pub async fn list_catalog_sources(req: HttpRequest, state: Arc<AppState>) -> Result<HttpResponse, WebError> {
    require!(authz::jwt_caller(&req, &state).await);
    match catalog_sources_response(&state).await {
        Ok(res) => Ok(res),
        Err(e) => Ok(super::respond::internal(&e)),
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CatalogSourceBody {
    url: String,
    current_password: Option<String>,
}

/// `POST /apps/catalog/sources`: adds an HTTPS third-party `index.json` catalog URL.
pub async fn add_catalog_source(
    req: HttpRequest,
    body: web::types::Json<CatalogSourceBody>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    require!(authz::acting_caller(&req, &state).await);
    require!(reauth(&state, body.current_password.as_deref()).await);
    let Some(url) = validate_catalog_source_url(&body.url) else {
        return Ok(HttpResponse::BadRequest().json(&refused("invalidUrl")));
    };
    if is_official_catalog_url(&state.stacks.catalog.plugin_catalog_urls(), &url) {
        return Ok(HttpResponse::Conflict().json(&refused("alreadyOfficial")));
    }
    let mut tx = match state.db.begin_with("BEGIN IMMEDIATE").await {
        Ok(tx) => tx,
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    let exists: Option<String> = match sqlx::query_scalar("SELECT url FROM plugin_catalog_source WHERE url = ?")
        .bind(&url)
        .fetch_optional(&mut *tx)
        .await
    {
        Ok(v) => v,
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    if exists.is_some() {
        let _ = tx.rollback().await;
        match reconcile_extra_catalog_sources(&state).await {
            Ok(changed) => {
                if changed {
                    spawn_catalog_refresh(&state);
                }
            }
            Err(e) => return Ok(super::respond::internal(&e)),
        }
        return match catalog_sources_response(&state).await {
            Ok(res) => Ok(res),
            Err(e) => Ok(super::respond::internal(&e)),
        };
    }
    let count: i64 = match sqlx::query_scalar("SELECT COUNT(*) FROM plugin_catalog_source")
        .fetch_one(&mut *tx)
        .await
    {
        Ok(n) => n,
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    if count >= MAX_EXTRA_CATALOG_SOURCES {
        let _ = tx.rollback().await;
        return Ok(HttpResponse::Conflict().json(&refused("tooManySources")));
    }
    let now = chrono::Utc::now().to_rfc3339();
    let inserted = match sqlx::query("INSERT OR IGNORE INTO plugin_catalog_source (url, created_at) VALUES (?, ?)")
        .bind(&url)
        .bind(now)
        .execute(&mut *tx)
        .await
    {
        Ok(res) => res.rows_affected() > 0,
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    if let Err(e) = tx.commit().await {
        return Ok(super::respond::internal(&e));
    }
    if inserted {
        if let Err(e) = reconcile_extra_catalog_sources(&state).await {
            return Ok(super::respond::internal(&e));
        }
        spawn_catalog_refresh(&state);
        super::admin::audit(&req, &state, Action::Write, format!("app catalog source add {url}")).await;
    }
    match catalog_sources_response(&state).await {
        Ok(res) => Ok(res),
        Err(e) => Ok(super::respond::internal(&e)),
    }
}

/// `DELETE /apps/catalog/sources`: removes a third-party catalog source URL.
pub async fn remove_catalog_source(
    req: HttpRequest,
    body: web::types::Json<CatalogSourceBody>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    require!(authz::acting_caller(&req, &state).await);
    require!(reauth(&state, body.current_password.as_deref()).await);
    let Some(url) = validate_catalog_source_url(&body.url) else {
        return Ok(HttpResponse::BadRequest().json(&refused("invalidUrl")));
    };
    let removed = match sqlx::query("DELETE FROM plugin_catalog_source WHERE url = ?")
        .bind(&url)
        .execute(&state.db)
        .await
    {
        Ok(res) => res.rows_affected() > 0,
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    if removed {
        if let Err(e) = reconcile_extra_catalog_sources(&state).await {
            return Ok(super::respond::internal(&e));
        }
        spawn_catalog_refresh(&state);
        super::admin::audit(&req, &state, Action::Write, format!("app catalog source remove {url}")).await;
    } else {
        match reconcile_extra_catalog_sources(&state).await {
            Ok(changed) => {
                if changed {
                    spawn_catalog_refresh(&state);
                }
            }
            Err(e) => return Ok(super::respond::internal(&e)),
        }
    }
    match catalog_sources_response(&state).await {
        Ok(res) => Ok(res),
        Err(e) => Ok(super::respond::internal(&e)),
    }
}

/// `GET /apps/catalog`: the desk app packages this agent offers, from what
/// it ships and the store's repositories; `POST /stacks/refresh` reads the
/// repositories again.
pub async fn catalog(req: HttpRequest, state: Arc<AppState>) -> Result<HttpResponse, WebError> {
    require!(authz::jwt_caller(&req, &state).await);
    let st = state.clone();
    tokio::spawn(async move {
        if st.stacks.catalog.refresh(false).await {
            keep_first_party(&st).await;
        }
    });
    let signers: HashMap<String, Option<String>> = match sqlx::query_as::<_, (String, Option<String>)>(
        "SELECT app_id, signed_by FROM desk_app_package",
    )
    .fetch_all(&state.db)
    .await
    {
        Ok(rows) => rows.into_iter().collect(),
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    let catalog = &state.stacks.catalog.desk;
    let offered: Vec<_> = catalog
        .ids()
        .iter()
        .filter_map(|id| catalog.resolve(id, signers.get(id).and_then(Option::as_deref)))
        .collect();
    let os = super::machine::systems();
    let apps: Vec<OfferedView> = offered
        .iter()
        .filter(|o| o.package.manifest.for_os(os))
        .filter(|o| {
            let m = &o.package.manifest;
            state.apps.withdrawn(&m.id(), &m.version, o.package.publisher_key.as_deref()).is_none()
        })
        .map(|o| OfferedView {
            id: o.package.manifest.id(),
            version: &o.package.manifest.version,
            sha256: &o.package.sha256,
            size: o.bytes.len(),
            manifest: &o.package.manifest,
            signed_by: o.package.signed_by,
            publisher_key: o.package.publisher_key.as_deref(),
            source: o.source,
            repo: o.repo.as_deref(),
        })
        .collect();
    Ok(HttpResponse::Ok().json(&serde_json::json!({ "apps": apps })))
}

#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
pub struct OfferedInstall {
    /// The package the admin looked at, and exactly what its manifest asks.
    sha256: String,
    permissions: Vec<String>,
    current_password: Option<String>,
}

/// `POST /apps/catalog/{id}/install`: the catalog's package. With the
/// password and what the admin saw (`sha256`, `permissions`), installed and
/// approved at once, so an update never leaves the app waiting; without a
/// body, installed as an upload is: waiting for approval.
pub async fn install_offered(
    req: HttpRequest,
    id: web::types::Path<String>,
    body: Option<web::types::Json<OfferedInstall>>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    require!(authz::acting_caller(&req, &state).await);
    let signer = match load(&state.db, &id).await {
        Ok(installed) => installed.and_then(|i| i.signed_by),
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    let Some(offered) = state.stacks.catalog.desk.resolve(&id, signer.as_deref()) else { return Ok(not_found()) };
    if !offered.package.manifest.for_os(super::machine::systems()) {
        return Ok(HttpResponse::Conflict().json(&refused("notForThisSystem")));
    }
    let Some(body) = body.map(|b| b.into_inner()) else {
        return match unpacked(offered).await {
            Ok(package) => install_package(&req, &state, package, Install::Upload).await,
            Err(e) => Ok(unpack_error_response(&e)),
        };
    };
    require!(reauth(&state, body.current_password.as_deref()).await);
    let asked: BTreeSet<&String> = offered.package.manifest.permissions.iter().collect();
    let given: BTreeSet<&String> = body.permissions.iter().collect();
    if body.sha256 != offered.package.sha256 || asked != given || body.permissions.len() != given.len() {
        return Ok(HttpResponse::Conflict().json(&refused("permissionsChanged")));
    }
    match unpacked(offered).await {
        Ok(package) => install_package(&req, &state, package, Install::Approved).await,
        Err(e) => Ok(unpack_error_response(&e)),
    }
}

pub async fn approve(
    req: HttpRequest,
    id: web::types::Path<String>,
    body: web::types::Json<Approval>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    require!(authz::acting_caller(&req, &state).await);
    let body = body.into_inner();
    require!(reauth(&state, body.current_password.as_deref()).await);
    let app = match load(&state.db, &id).await {
        Ok(Some(app)) => app,
        Ok(None) => return Ok(not_found()),
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    // Exactly what the manifest asks for: an approval of something else is
    // a screen out of date.
    let asked: BTreeSet<&String> = app.manifest.permissions.iter().collect();
    let given: BTreeSet<&String> = body.permissions.iter().collect();
    if body.sha256 != app.sha256 || asked != given || body.permissions.len() != given.len() {
        return Ok(HttpResponse::Conflict().json(&serde_json::json!({ "error": "permissionsChanged", "app": app })));
    }
    let _revoking = state.apps.revoking.lock().await;
    // Reload under `revoking` so a replacement arriving before we acquired the
    // lock is detected and never returns stale success.
    let current = match load(&state.db, &app.id).await {
        Ok(Some(cur)) if cur.sha256 == app.sha256 => cur,
        Ok(_) => return Ok(HttpResponse::Conflict().json(&refused("permissionsChanged"))),
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    if state.apps.withdrawn(&current.id, &current.version, current.publisher_key.as_deref()).is_some() {
        return Ok(put_refused(PutError::Revoked));
    }
    if current.approved_permissions.is_some() {
        let resumed_epoch = if state.apps.stopped(&current.id).is_some() {
            Some(state.apps.remove_plugin_probes(&current.id))
        } else {
            None
        };
        drop(_revoking);
        if let Some(epoch) = resumed_epoch {
            tell_own(
                &state,
                &current.id,
                HookEvent::PluginEnabled(VersionChange { previous: None, version: current.version.clone() }),
                epoch,
            );
            audit(&req, &state, Action::Write, format!("app approve {} {} {}", current.id, current.version, current.sha256)).await;
            state.desk.send(DeskEvent::Apps);
        }
        return Ok(HttpResponse::Ok().json(&current));
    }
    let pending_previous: Option<String> = match sqlx::query_scalar(
        "SELECT previous_approved_version FROM desk_app_package WHERE app_id = ? AND sha256 = ?",
    )
    .bind(&current.id)
    .bind(&current.sha256)
    .fetch_optional(&state.db)
    .await
    {
        Ok(v) => v.flatten(),
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    let granted = grant(&state.db, &current).await;
    let approved_epoch = if matches!(granted, Ok(true)) {
        // Bump epoch while still holding `revoking` so a concurrent replacement
        // cannot slip in between `grant` and `remove_plugin_probes`.
        Some(state.apps.remove_plugin_probes(&current.id))
    } else {
        None
    };
    drop(_revoking);
    match granted {
        Ok(true) => {
            if let Some(epoch) = approved_epoch {
                tell_running(&state, &current, pending_previous.or_else(|| current.previous_version.clone()), epoch);
            }
            audit(&req, &state, Action::Write, format!("app approve {} {} {}", current.id, current.version, current.sha256)).await;
            state.desk.send(DeskEvent::Apps);
            match load(&state.db, &current.id).await {
                Ok(Some(app)) => Ok(HttpResponse::Ok().json(&app)),
                Ok(None) => Ok(not_found()),
                Err(e) => Ok(super::respond::internal(&e)),
            }
        }
        // Replaced or concurrently approved between the read and the write.
        Ok(false) => match load(&state.db, &current.id).await {
            Ok(Some(reloaded)) if reloaded.sha256 == current.sha256 && reloaded.approved_permissions.is_some() => {
                Ok(HttpResponse::Ok().json(&reloaded))
            }
            Ok(_) => Ok(HttpResponse::Conflict().json(&refused("permissionsChanged"))),
            Err(e) => Ok(super::respond::internal(&e)),
        },
        Err(e) => Ok(super::respond::internal(&e)),
    }
}

/// A probe the agent runs for an app on its own.
#[derive(Serialize)]
struct ProbeCadence {
    id: String,
    /// While someone watches the machine, and otherwise.
    focused_secs: u64,
    background_secs: u64,
}

/// What an app's backend used since it was loaded (`usage` null before its first
/// call), and how often it is run for its probes.
pub async fn usage(req: HttpRequest, id: web::types::Path<String>, state: Arc<AppState>) -> Result<HttpResponse, WebError> {
    require!(authz::jwt_caller(&req, &state).await);
    match load(&state.db, &id).await {
        Ok(Some(_)) => {}
        Ok(None) => return Ok(not_found()),
        Err(e) => return Ok(super::respond::internal(&e)),
    }
    let sha = backend_sha(&state.db, &id).await.unwrap_or_default();
    let probes = state.apps.probe_specs.locked().get(&sha).cloned().unwrap_or_default();
    let probes: Vec<_> = probes
        .into_iter()
        .filter_map(|p| {
            let secs = |focused| p.tier.interval_ms(focused).map(|ms| ms / 1000);
            Some(ProbeCadence { focused_secs: secs(true)?, background_secs: secs(false)?, id: p.id })
        })
        .collect();
    let usage = state.apps.usage(&id, &sha).map(|u| serde_json::json!({ "since_secs": u.loaded_secs, "peak_memory": u.peak_memory, "total": u.total() }));
    Ok(HttpResponse::Ok().json(&serde_json::json!({ "usage": usage, "probes": probes })))
}

#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
pub struct RollbackRequest {
    current_password: Option<String>,
    /// The `previous_version` shown to the admin; when provided, rollback
    /// returns `409 versionChanged` if another update changed it meanwhile.
    #[serde(default)]
    expected_version: Option<String>,
}

/// Puts back the version an app's last update replaced (`roll_back`).
pub async fn rollback(
    req: HttpRequest,
    id: web::types::Path<String>,
    body: web::types::Json<RollbackRequest>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    require!(authz::acting_caller(&req, &state).await);
    require!(reauth(&state, body.current_password.as_deref()).await);
    let (app, before, now) = match roll_back(&state, &id, body.expected_version.as_deref()).await {
        Ok(Some(res)) => res,
        Ok(None) => return Ok(not_found()),
        Err(e) => return Ok(put_refused(e)),
    };
    let epoch = replaced(&state, &app, before.filter(|sha| now.as_ref() != Some(sha))).await;
    state.blobs.collect_soon(&state.db);
    let change = VersionChange { previous: app.rolled_back_from.clone(), version: app.version.clone() };
    tell_own(&state, &app.id, HookEvent::PluginUpdated(change), epoch);
    audit(&req, &state, Action::Write, format!("app rollback {} {} {}", app.id, app.version, app.sha256)).await;
    state.desk.send(DeskEvent::Apps);
    Ok(HttpResponse::Ok().json(&app))
}

/// Lets an app that was stopped for failing over and over run again.
pub async fn resume(
    req: HttpRequest,
    id: web::types::Path<String>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    require!(authz::acting_caller(&req, &state).await);
    if state.apps.revoked(&id).is_some() {
        return Ok(put_refused(PutError::Revoked));
    }
    let Some(epoch) = state.apps.resume(&id) else {
        return Ok(not_found());
    };
    if let Ok(Some(app)) = load(&state.db, &id).await
        && app.approved_permissions.is_some()
    {
        tell_own(
            &state,
            &app.id,
            HookEvent::PluginEnabled(VersionChange { previous: None, version: app.version }),
            epoch,
        );
    }
    audit(&req, &state, Action::Write, format!("app resume {}", id.as_str())).await;
    state.desk.send(DeskEvent::Apps);
    Ok(HttpResponse::NoContent().build())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AgentCommands {
    /// All it may run from now on.
    commands: Vec<String>,
    current_password: Option<String>,
    /// Package digest the operator reviewed; rejects concurrent package swaps.
    #[serde(default)]
    sha256: Option<String>,
}

/// `PUT /apps/{id}/agent`: which of the app's commands agents may run, of those
/// its manifest calls fit for one.
pub async fn allow_agent(
    req: HttpRequest,
    id: web::types::Path<String>,
    body: web::types::Json<AgentCommands>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    require!(authz::acting_caller(&req, &state).await);
    let AgentCommands { commands, current_password, sha256 } = body.into_inner();
    require!(reauth(&state, current_password.as_deref()).await);
    let _revoking = state.apps.revoking.lock().await;
    if state.apps.revoked(&id).is_some() {
        return Ok(put_refused(PutError::Revoked));
    }
    let app = match load(&state.db, &id).await {
        Ok(Some(app)) => app,
        Ok(None) => return Ok(not_found()),
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    if state.apps.withdrawn(&app.id, &app.version, app.publisher_key.as_deref()).is_some() {
        return Ok(put_refused(PutError::Revoked));
    }
    if app.approved_permissions.is_none() {
        return Ok(HttpResponse::Conflict().json(&refused("notApproved")));
    }
    if sha256.as_deref().is_some_and(|expected| expected != app.sha256) {
        return Ok(HttpResponse::Conflict().json(&refused("permissionsChanged")));
    }
    let fit = |id: &String| app.manifest.commands.iter().any(|c| c.agent && c.id == *id);
    let allowed: BTreeSet<&String> = commands.iter().collect();
    if !commands.iter().all(fit) || allowed.len() != commands.len() {
        return Ok(HttpResponse::BadRequest().json(&refused("invalidCommands")));
    }
    let stored = (!allowed.is_empty()).then(|| serde_json::json!(allowed).to_string());
    // Of the package looked at: one put in its place meanwhile asks for its own.
    let done = sqlx::query(
        "UPDATE desk_app_package SET agent_commands = ? WHERE app_id = ? AND sha256 = ? AND approved_permissions IS NOT NULL",
    )
    .bind(stored)
    .bind(&app.id)
    .bind(&app.sha256)
    .execute(&state.db)
    .await;
    match done {
        Ok(r) if r.rows_affected() == 0 => return Ok(HttpResponse::Conflict().json(&refused("permissionsChanged"))),
        Ok(_) => {}
        Err(e) => return Ok(super::respond::internal(&e)),
    }
    state.apps.cancel_agent_commands(&app.id);
    drop(_revoking);
    audit(&req, &state, Action::Write, format!("app agent commands {} [{}]", app.id, commands.join(" "))).await;
    state.desk.send(DeskEvent::Apps);
    match load(&state.db, &app.id).await {
        Ok(Some(app)) => Ok(HttpResponse::Ok().json(&app)),
        Ok(None) => Ok(not_found()),
        Err(e) => Ok(super::respond::internal(&e)),
    }
}

pub async fn remove(
    req: HttpRequest,
    id: web::types::Path<String>,
    body: Option<web::types::Json<Reauth>>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    require!(authz::acting_caller(&req, &state).await);
    let password = body.and_then(|b| b.into_inner().current_password);
    require!(reauth(&state, password.as_deref()).await);
    let _removing = state.apps.lock_removing(&id).await;
    // Capture epoch BEFORE loading so a replacement landing between `load` and
    // hook delivery invalidates this `PluginDisabling` instead of delivering
    // the previous version's teardown event to the new package.
    let epoch = state.apps.probe_app_epoch(&id);
    if let Ok(Some(app)) = load(&state.db, &id).await
        && app.approved_permissions.is_some()
    {
        // Its last call, while its store and its permissions are still there. A
        // short one: the owner waits for it.
        let event = HookEvent::PluginDisabling(VersionChange { previous: None, version: app.version });
        let _ = tokio::time::timeout(hooks::LAST_CALL, hooks::tell_at_epoch(&state, &event, &id, epoch)).await;
    }
    let mut tx = match state.db.begin_with("BEGIN IMMEDIATE").await {
        Ok(tx) => tx,
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    // Verify parent package exists before deleting any child rows so a missing
    // app never deletes unrelated state.
    let exists: Option<i64> = match sqlx::query_scalar("SELECT 1 FROM desk_app_package WHERE app_id = ?")
        .bind(id.as_str())
        .fetch_optional(&mut *tx)
        .await
    {
        Ok(v) => v,
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    if exists.is_none() {
        return Ok(not_found());
    }
    let backend: Option<String> = match sqlx::query_scalar(
        "SELECT sha256 FROM desk_app_file WHERE app_id = ? AND path = 'backend.wasm'",
    )
    .bind(id.as_str())
    .fetch_optional(&mut *tx)
    .await
    {
        Ok(v) => v,
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    let files = sqlx::query("DELETE FROM desk_app_file WHERE app_id = ?").bind(id.as_str()).execute(&mut *tx).await;
    // What its users kept goes with it: an app installed later under this id
    // starts with nothing of theirs.
    let kept = sqlx::query("DELETE FROM desk_app_storage WHERE app_id = ?").bind(id.as_str()).execute(&mut *tx).await;
    if let Err(e) = kept {
        return Ok(super::respond::internal(&e));
    }
    if let Err(e) = settings::forget(&mut tx, &id).await {
        return Ok(super::respond::internal(&e));
    }
    let schedules = sqlx::query("DELETE FROM plugin_task_schedule WHERE app_id = ?").bind(id.as_str()).execute(&mut *tx).await;
    if let Err(e) = schedules {
        return Ok(super::respond::internal(&e));
    }
    let package = sqlx::query("DELETE FROM desk_app_package WHERE app_id = ?").bind(id.as_str()).execute(&mut *tx).await;
    match (files, package) {
        (Ok(_), Ok(r)) => {
            if r.rows_affected() == 0 {
                return Ok(not_found());
            }
            // A first-party app the agent installs on its own stays removed.
            // Check both the resolved catalog entry and the local bundled entry
            // so a store entry cannot bypass decline tracking.
            let is_auto = state.stacks.catalog.desk.get(&id).is_some_and(|o| is_first_party_auto_install(&o))
                || state.stacks.catalog.desk.bundled(&id).is_some_and(|o| is_first_party_auto_install(&o));
            if is_auto {
                let declined = sqlx::query("INSERT INTO desk_app_declined (app_id, declined_at) VALUES (?, ?) ON CONFLICT(app_id) DO NOTHING")
                    .bind(id.as_str())
                    .bind(chrono::Utc::now().to_rfc3339())
                    .execute(&mut *tx)
                    .await;
                if let Err(e) = declined {
                    return Ok(super::respond::internal(&e));
                }
            }
            if let Err(e) = tx.commit().await {
                return Ok(super::respond::internal(&e));
            }
            // Bump lifecycle epoch and cancel background runs immediately so
            // in-flight `/call`, `/ui`, and job invocations stop recreating dirs.
            state.apps.remove_plugin_probes(&id);
            check_revoked(&state).await;
            state.blobs.collect_soon(&state.db);
            if let Some(sha) = backend {
                forget_if_unused(&state, &id, &sha).await;
            }
            // Its job ends before its folder and published metrics go so a
            // finishing job cannot repopulate orphaned metric series.
            if let Some(job) = state.apps.end_jobs(&id) {
                for _ in 0..50 {
                    if !job.job.running() {
                        break;
                    }
                    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
                }
            }
            state.apps.remove_plugin_metrics(&id);
            state.apps.remove_plugin_store(&id).await;
            let (apps, app) = (state.apps.clone(), id.to_string());
            let _ = tokio::task::spawn_blocking(move || apps.forget_data(&app)).await;
            audit(&req, &state, Action::Write, format!("app remove {}", id.as_str())).await;
            state.desk.send(DeskEvent::Apps);
            Ok(HttpResponse::NoContent().build())
        }
        (Err(e), _) | (_, Err(e)) => Ok(super::respond::internal(&e)),
    }
}

pub async fn launch(
    req: HttpRequest,
    id: web::types::Path<String>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    let caller = require!(authz::jwt_caller(&req, &state).await);
    let app = match load(&state.db, &id).await {
        Ok(Some(app)) if app.approved_permissions.is_some() => app,
        Ok(_) => return Ok(not_found()),
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    if state.apps.revoked(&app.id).is_some() {
        return Ok(HttpResponse::Forbidden().json(&refused("appRevoked")));
    }
    let ticket = mint_ticket(&state, &app.id, &app.sha256, caller.since, chrono::Utc::now().timestamp());
    Ok(HttpResponse::Ok().json(&serde_json::json!({
        "url": format!("/api/v1/apps/{}/ui/{ticket}/{FRAME_PAGE}", app.id),
        // The desk's design system, which the app's frame loads to look like
        // the desk without carrying any of it (`api::assets::desk_app`).
        "stylesheet": "/desk-app/desk.css",
        "version": app.version,
    })))
}

pub async fn ui(
    path: web::types::Path<(String, String, String)>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    let (id, ticket, file) = path.into_inner();

    let Some(owner) = authz::caller(&state).await else {
        return Ok(HttpResponse::Forbidden().json(&refused("ticket")));
    };
    let package: Option<(String, Option<String>)> =
        match sqlx::query_as("SELECT sha256, approved_permissions FROM desk_app_package WHERE app_id = ?")
            .bind(&id)
            .fetch_optional(&state.db)
            .await
        {
            Ok(v) => v,
            Err(e) => return Ok(super::respond::internal(&e)),
        };
    let Some((sha256, Some(_))) = package else { return Ok(not_found()) };
    if !ticket_ok(&state, &ticket, &id, &sha256, owner.since, chrono::Utc::now().timestamp()) {
        return Ok(HttpResponse::Forbidden().json(&refused("ticket")));
    }
    if state.apps.revoked(&id).is_some() {
        return Ok(HttpResponse::Forbidden().json(&refused("appRevoked")));
    }
    if file == FRAME_PAGE {
        return Ok(frame_page(&id));
    }
    let file = format!("ui/{file}");
    if !valid_entry_path(&file) {
        return Ok(not_found());
    }
    let sha: Option<String> = match sqlx::query_scalar("SELECT sha256 FROM desk_app_file WHERE app_id = ? AND path = ?")
        .bind(&id)
        .bind(&file)
        .fetch_optional(&state.db)
        .await
    {
        Ok(s) => s,
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    let Some(sha) = sha else { return Ok(not_found()) };
    let bytes = match state.blobs.read(&sha).await {
        Ok(Some(bytes)) => bytes,
        Ok(None) => return Ok(not_found()),
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    Ok(HttpResponse::Ok()
        .content_type(mime_of(&file))
        .header("content-security-policy", UI_CSP)
        .header("x-content-type-options", "nosniff")
        .header("referrer-policy", "no-referrer")
        // Module scripts load with CORS even from the bundle itself: the
        // frame's origin is opaque. No credentials ride on these requests.
        .header("access-control-allow-origin", "*")
        .header("cross-origin-resource-policy", "cross-origin")
        .header("cache-control", "private, max-age=300")
        .body(bytes))
}

/// `GET /apps/{id}/asset/{path}*`: serves a validated packaged image asset
/// (`asset://...` or `manifest.icon`) belonging to an installed app.
pub async fn asset(
    req: HttpRequest,
    path: web::types::Path<(String, String)>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    if let Err(resp) = authz::jwt_caller(&req, &state).await {
        return Ok(resp);
    }
    let (id, rel_path) = path.into_inner();
    let Ok(norm) = sbm_app_runtime::image::validate_asset_rel_path(&rel_path) else {
        return Ok(not_found());
    };
    let row: Option<(String, i64)> = match sqlx::query_as(
        "SELECT sha256, size FROM desk_app_file WHERE app_id = ? AND path = ?",
    )
    .bind(&id)
    .bind(&norm)
    .fetch_optional(&state.db)
    .await
    {
        Ok(r) => r,
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    let Some((sha, size)) = row else { return Ok(not_found()) };
    if size <= 0 || size > sbm_app_runtime::image::MAX_PLUGIN_ASSET_BYTES as i64 {
        return Ok(not_found());
    }
    let etag = format!("\"{sha}\"");
    if req
        .headers()
        .get("if-none-match")
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.trim() == etag)
    {
        return Ok(HttpResponse::NotModified()
            .header("etag", etag)
            .header("cache-control", "private, no-cache")
            .build());
    }
    let bytes = match state.blobs.read(&sha).await {
        Ok(Some(bytes)) => bytes,
        Ok(None) => return Ok(not_found()),
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    let Ok(mime) = sbm_app_runtime::image::validate_packaged_image(
        &norm,
        &bytes,
        sbm_app_runtime::image::MAX_PLUGIN_ASSET_BYTES,
    ) else {
        return Ok(not_found());
    };
    Ok(HttpResponse::Ok()
        .content_type(mime)
        .header("etag", etag)
        .header("content-security-policy", "default-src 'none'; sandbox")
        .header("x-content-type-options", "nosniff")
        .header("referrer-policy", "no-referrer")
        .header("cache-control", "private, no-cache")
        .body(bytes))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn manifest() -> Manifest {
        Manifest {
            publisher: "acme".into(),
            name: "notes".into(),
            version: "1.0.0".into(),
            api: 1,
            kind: "web".into(),
            title: serde_json::json!({ "en": "Notes", "de": "Notizen" }),
            description: Some(serde_json::json!("Notes kept on the server.")),
            glyph: "sticky_note_2".into(),
            tone: "amber".into(),
            icon: None,
            permissions: vec!["notifications".into()],
            instances: Some(2),
            size: Some(Size { width: 800, height: 600 }),
            min_size: None,
            opens: Some(Opens { dirs: false, ext: vec!["md".into(), "txt".into()] }),
            keywords: vec![],
            os: Vec::new(),
            min_host_version: BTreeMap::new(),
            max_host_version: BTreeMap::new(),
            hosts: Vec::new(),
            card_slot: None,
            exec_allow: Vec::new(),
            http_allow: Vec::new(),
            settings: Vec::new(),
            commands: Vec::new(),
            watch_metrics: Vec::new(),
            guards: None,
            dependencies: Vec::new(),
        }
    }

    /// The examples and the template are what app authors copy: each must be
    /// a manifest the agent takes.
    #[test]
    fn shipped_manifests_are_accepted() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
        for path in ["examples/desk-app-hello", "examples/desk-app-uptime", "sdk/template"] {
            let text = std::fs::read_to_string(root.join(path).join("manifest.json")).unwrap();
            let m: Manifest = serde_json::from_str(&text).unwrap_or_else(|e| panic!("{path}: {e}"));
            assert_eq!(check_manifest(&m, false), Ok(()), "{path}");
        }
    }

    #[test]
    fn a_manifest_is_checked_field_by_field() {
        assert_eq!(check_manifest(&manifest(), false), Ok(()));
        let mut ours = manifest();
        ours.publisher = "serverbox".into();
        assert_eq!(check_manifest(&ours, true), Ok(()), "signed by a first-party key");
        type Case = (fn(&mut Manifest), &'static str);
        let cases: Vec<Case> = vec![
            (|m| m.publisher = "serverbox".into(), "invalidId"),
            (|m| m.publisher = "a".into(), "invalidId"),
            (|m| m.publisher = "Acme".into(), "invalidId"),
            (|m| m.publisher = "ac.me".into(), "invalidId"),
            (|m| m.name = String::new(), "invalidId"),
            (|m| m.name = "my-notes".into(), "invalidId"),
            (|m| m.version = String::new(), "invalidVersion"),
            (|m| m.api = 3, "unsupportedApi"),
            // A backend of API 1 was a core module the agent no longer runs.
            (|m| m.kind = "wasm".into(), "unsupportedApi"),
            (|m| (m.kind, m.api, m.permissions) = ("wasm".into(), 2, vec!["files.read".into()]), "invalidPermission"),
            (|m| m.kind = "native".into(), "invalidKind"),
            (|m| m.title = serde_json::json!({ "de": "Notizen" }), "invalidTitle"),
            (|m| m.title = serde_json::json!(""), "invalidTitle"),
            (|m| m.description = Some(serde_json::json!({ "de": "Notizen" })), "invalidDescription"),
            (|m| m.description = Some(serde_json::json!("x".repeat(601))), "invalidDescription"),
            (|m| m.glyph = "<svg>".into(), "invalidGlyph"),
            (|m| m.icon = Some("../escape.png".into()), "invalidIcon"),
            (|m| m.icon = Some("assets/icon.exe".into()), "invalidIcon"),
            (|m| m.icon = Some("icon.png".into()), "invalidIcon"),
            (|m| m.tone = "red".into(), "invalidTone"),
            (|m| m.permissions = vec!["exec".into()], "invalidPermission"),
            (|m| m.permissions = vec!["background".into(), "background".into()], "invalidPermission"),
            (|m| m.instances = Some(0), "invalidInstances"),
            (|m| m.size = Some(Size { width: 10, height: 10 }), "invalidSize"),
            (|m| m.opens = Some(Opens { dirs: false, ext: vec![".md".into()] }), "invalidOpens"),
            (|m| m.os = vec!["Ubuntu 26.04".into()], "invalidOs"),
            (|m| m.hosts = vec!["cli".into()], "invalidHosts"),
            (|m| m.hosts = vec!["monitor".into(), "monitor".into()], "invalidHosts"),
            (|m| m.hosts = vec!["app".into()], "unsupportedHost"),
            (|m| m.min_host_version = [("monitor".into(), "1".into())].into(), "invalidHostVersion"),
            (|m| m.min_host_version = [("monitor".into(), "999.0.0".into())].into(), "unsupportedHostVersion"),
            (|m| m.max_host_version = [("monitor".into(), "0.0.1".into())].into(), "unsupportedHostVersion"),
            (|m| m.http_allow = vec!["169.254.169.254".into()], "invalidHttpAllow"),
            (|m| m.http_allow = vec!["*".into()], "invalidHttpAllow"),
            (
                |m| {
                    m.dependencies = vec![sbm_app_runtime::deps::ManifestDependency {
                        tool: "smartctl;id".into(),
                        required: false,
                        group: None,
                        purpose: None,
                        os: Vec::new(),
                        packages: BTreeMap::new(),
                        manual_only: false,
                    }]
                },
                "invalidDependencies",
            ),
        ];
        for (change, code) in cases {
            let mut m = manifest();
            change(&mut m);
            assert_eq!(check_manifest(&m, false).map_err(|r| r.error), Err(code), "{m:?}");
        }

        // The App's own range says nothing of this host.
        let mut for_a_newer_app = manifest();
        for_a_newer_app.min_host_version = [("app".into(), "999.0.0".into())].into();
        assert_eq!(check_manifest(&for_a_newer_app, false), Ok(()));

        // Forward compatibility: unknown optional fields in manifest.json are ignored.
        let mut with_future_field = serde_json::to_value(manifest()).unwrap();
        with_future_field["futureCapabilityFlag"] = serde_json::json!({ "v": 2 });
        let parsed: Manifest = serde_json::from_value(with_future_field).unwrap();
        assert_eq!(check_manifest(&parsed, false), Ok(()));
    }

    #[test]
    fn entry_paths_stay_inside_the_package() {
        for ok in ["manifest.json", "ui/index.html", "ui/assets/app-1.js"] {
            assert!(valid_entry_path(ok), "{ok}");
        }
        for bad in ["/etc/passwd", "ui/../x", "ui/./x", "ui//x", "ui\\x", "ui/.hidden", "", "ui/a b"] {
            assert!(!valid_entry_path(bad), "{bad}");
        }
    }

    #[test]
    fn bundled_first_party_plugin_manifests_are_accepted() {
        let plugins_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../plugins");
        let mut checked = 0usize;
        for entry in std::fs::read_dir(&plugins_dir).unwrap().flatten() {
            let manifest_path = entry.path().join("manifest.json");
            if !manifest_path.is_file() {
                continue;
            }
            let text = std::fs::read_to_string(&manifest_path).unwrap();
            let m: Manifest = serde_json::from_str(&text)
                .unwrap_or_else(|e| panic!("{}: {e}", manifest_path.display()));
            assert_eq!(check_manifest(&m, true), Ok(()), "{}", manifest_path.display());
            assert_eq!(
                check_manifest(&m, false),
                Err(refused("invalidId")),
                "{}: unsigned serverbox.* manifest must be rejected",
                manifest_path.display()
            );
            assert!(
                !m.os.iter().any(|o| o == "darwin"),
                "{}: use \"macos\" rather than \"darwin\" in os list",
                manifest_path.display()
            );
            checked += 1;
        }
        assert!(checked >= 13, "expected bundled plugins under plugins/, found {checked}");
    }

    #[test]
    fn first_party_auto_install_policy_rejects_unsigned_remote_store() {
        use crate::apps::catalog::{Offered, Source};
        let make = |publisher: &str, signed_by: Option<&'static str>, source: Source| {
            let mut m = manifest();
            m.publisher = publisher.into();
            Offered {
                bytes: Vec::new().into(),
                package: Listing {
                    manifest: m,
                    sha256: "0".repeat(64),
                    signed_by,
                    publisher_key: None,
                },
                source,
                repo: None,
            }
        };
        assert!(is_first_party_auto_install(&make("serverbox", Some("serverbox-plugin-mldsa87-2026"), Source::Store)));
        assert!(!is_first_party_auto_install(&make("lk", None, Source::Bundled)));
        assert!(!is_first_party_auto_install(&make("lk", None, Source::Store)));
        assert!(!is_first_party_auto_install(&make("acme", None, Source::Bundled)));
    }

    #[test]
    fn auto_upgrade_policy_respects_approval_and_trust_direction() {
        let make_installed = |version: &str, signed_by: Option<&str>, approved: bool| Installed {
            id: "serverbox.gpu".into(),
            manifest: manifest(),
            version: version.into(),
            sha256: "a".repeat(64),
            signed_by: signed_by.map(str::to_string),
            approved_permissions: approved.then(Vec::new),
            agent_commands: Vec::new(),
            installed_at: String::new(),
            approved_at: None,
            publisher_key: None,
            native_ui: true,
            stopped: None,
            revoked: None,
            previous_version: None,
            rolled_back_from: None,
        };
        let make_pkg = |version: &str, signed_by: Option<&'static str>| {
            let mut m = manifest();
            m.publisher = "serverbox".into();
            m.name = "gpu".into();
            m.version = version.into();
            Listing {
                manifest: m,
                sha256: "b".repeat(64),
                signed_by,
                publisher_key: None,
            }
        };
        // Unapproved manual upload is never overwritten automatically.
        assert!(!should_auto_upgrade(&make_installed("0.1.0", None, false), &make_pkg("0.2.0", None)));
        assert!(!should_auto_upgrade(&make_installed("0.1.0", None, false), &make_pkg("0.2.0", Some("serverbox-plugin-mldsa87-2026"))));
        // Approved unsigned upgrades to newer unsigned or one-way to signed.
        assert!(should_auto_upgrade(&make_installed("0.1.0", None, true), &make_pkg("0.2.0", None)));
        assert!(should_auto_upgrade(&make_installed("0.1.0", None, true), &make_pkg("0.2.0", Some("serverbox-plugin-mldsa87-2026"))));
        // Signed never downgrades to unsigned or switches keys.
        assert!(!should_auto_upgrade(&make_installed("0.1.0", Some("serverbox-plugin-mldsa87-2026"), true), &make_pkg("0.2.0", None)));
        assert!(!should_auto_upgrade(&make_installed("0.1.0", Some("serverbox-plugin-mldsa87-2026"), true), &make_pkg("0.2.0", Some("other-key"))));
        // Signed upgrades to newer same-key signed only; unsigned upgrades to
        // same-version signed when bytes differ (one-way trust upgrade).
        assert!(should_auto_upgrade(&make_installed("0.1.0", Some("serverbox-plugin-mldsa87-2026"), true), &make_pkg("0.2.0", Some("serverbox-plugin-mldsa87-2026"))));
        assert!(!should_auto_upgrade(&make_installed("0.2.0", Some("serverbox-plugin-mldsa87-2026"), true), &make_pkg("0.2.0", Some("serverbox-plugin-mldsa87-2026"))));
        assert!(should_auto_upgrade(&make_installed("0.2.0", None, true), &make_pkg("0.2.0", Some("serverbox-plugin-mldsa87-2026"))));
        assert!(!should_auto_upgrade(&make_installed("0.2.0", None, true), &make_pkg("0.2.0", None)));
        // Retired pre-ML-DSA-87 first-party key migrates one-way to the active
        // ML-DSA-87 key for both newer and same-version packages, never to
        // unsigned or another key, and never in reverse.
        assert!(should_auto_upgrade(&make_installed("0.1.0", Some("serverbox-2026"), true), &make_pkg("0.2.0", Some("serverbox-plugin-mldsa87-2026"))));
        assert!(should_auto_upgrade(&make_installed("0.2.0", Some("serverbox-2026"), true), &make_pkg("0.2.0", Some("serverbox-plugin-mldsa87-2026"))));
        assert!(!should_auto_upgrade(&make_installed("0.1.0", Some("serverbox-2026"), false), &make_pkg("0.2.0", Some("serverbox-plugin-mldsa87-2026"))));
        assert!(!should_auto_upgrade(&make_installed("0.1.0", Some("serverbox-2026"), true), &make_pkg("0.2.0", None)));
        assert!(!should_auto_upgrade(&make_installed("0.1.0", Some("serverbox-2026"), true), &make_pkg("0.2.0", Some("other-key"))));
        assert!(!should_auto_upgrade(&make_installed("0.1.0", Some("serverbox-plugin-mldsa87-2026"), true), &make_pkg("0.2.0", Some("serverbox-2026"))));
        let mut same_sha = make_pkg("0.2.0", Some("serverbox-plugin-mldsa87-2026"));
        same_sha.sha256 = "a".repeat(64);
        assert!(!should_auto_upgrade(&make_installed("0.2.0", None, true), &same_sha));
    }

    #[test]
    fn validate_catalog_source_url_enforces_https_and_canonicalizes() {
        assert_eq!(
            validate_catalog_source_url("  HTTPS://EXAMPLE.COM:443/plugins/index.json  "),
            Some("https://example.com/plugins/index.json".to_string())
        );
        assert_eq!(validate_catalog_source_url(""), None);
        assert_eq!(validate_catalog_source_url("http://192.168.1.10:8080/index.json"), None);
        assert_eq!(validate_catalog_source_url("https://example.com/index.json#frag"), None);
        assert_eq!(validate_catalog_source_url("https://example.com/index.json?token=secret"), None);
        assert_eq!(validate_catalog_source_url("https://example.com/index.json?"), None);
        assert_eq!(validate_catalog_source_url("ftp://example.com/index.json"), None);
        assert_eq!(validate_catalog_source_url("https://user:pass@example.com/index.json"), None);
        assert_eq!(validate_catalog_source_url(&format!("https://example.com/{}", "a".repeat(2050))), None);
        assert!(is_official_catalog_url(
            &["https://serverbox.lollipopkit.com/plugins/index.json".to_string()],
            "https://serverbox.lollipopkit.com/plugins/index.json"
        ));
        assert!(is_official_catalog_url(
            &["https://serverbox.lollipopkit.com/plugins/index.json".to_string()],
            "HTTPS://SERVERBOX.LOLLIPOPKIT.COM:443/plugins/index.json"
        ));
        assert!(!is_official_catalog_url(
            &["https://serverbox.lollipopkit.com/plugins/index.json".to_string()],
            "https://third.example/plugins/index.json"
        ));
    }

    #[test]
    fn select_first_party_offer_falls_back_to_bundled_for_extra_source() {
        use crate::apps::catalog::Source;

        let bytes = include_bytes!("../../../store/desk/serverbox.cleanup.fsba");
        let make = |id: &str, version: &str, source: Source, signed_by: Option<&'static str>, repo: Option<&str>| {
            let mut package = read_package(bytes).unwrap();
            let (pub_name, name) = id.split_once('.').unwrap();
            package.manifest.publisher = pub_name.into();
            package.manifest.name = name.into();
            package.manifest.version = version.into();
            package.signed_by = signed_by;
            Arc::new(Offered {
                bytes: bytes[..].into(),
                package: package.into(),
                source,
                repo: repo.map(str::to_string),
            })
        };

        let extra_url = "https://extra.example/index.json";
        let official_url = "https://official.example/index.json";
        let extra_sources = HashSet::from([extra_url.to_string()]);

        // Extra-source offer falls back to compatible bundled copy.
        let catalog = DeskCatalog::for_test(
            BTreeMap::from([(
                "serverbox.cleanup".into(),
                make("serverbox.cleanup", "1.1.0", Source::Bundled, Some("serverbox-plugin-mldsa87-2026"), None),
            )]),
            BTreeMap::from([(
                "serverbox.cleanup".into(),
                make("serverbox.cleanup", "2.0.0", Source::Store, Some("serverbox-plugin-mldsa87-2026"), Some(extra_url)),
            )]),
        );
        let picked = select_first_party_offer(&catalog, "serverbox.cleanup", Some("serverbox-plugin-mldsa87-2026"), &extra_sources).unwrap();
        assert_eq!(picked.source, Source::Bundled);
        assert_eq!(picked.package.manifest.version, "1.1.0");

        // Extra-source offer with no bundled copy returns None.
        let no_bundled = DeskCatalog::for_test(
            BTreeMap::new(),
            BTreeMap::from([(
                "serverbox.cleanup".into(),
                make("serverbox.cleanup", "2.0.0", Source::Store, Some("serverbox-plugin-mldsa87-2026"), Some(extra_url)),
            )]),
        );
        assert!(select_first_party_offer(&no_bundled, "serverbox.cleanup", Some("serverbox-plugin-mldsa87-2026"), &extra_sources).is_none());

        // Incompatible unsigned bundled copy is rejected when installed copy is signed.
        let unsigned_bundled = DeskCatalog::for_test(
            BTreeMap::from([(
                "serverbox.cleanup".into(),
                make("serverbox.cleanup", "1.1.0", Source::Bundled, None, None),
            )]),
            BTreeMap::from([(
                "serverbox.cleanup".into(),
                make("serverbox.cleanup", "2.0.0", Source::Store, Some("serverbox-plugin-mldsa87-2026"), Some(extra_url)),
            )]),
        );
        assert!(select_first_party_offer(&unsigned_bundled, "serverbox.cleanup", Some("serverbox-plugin-mldsa87-2026"), &extra_sources).is_none());

        // Official-repo store offer is kept as-is.
        let official_catalog = DeskCatalog::for_test(
            BTreeMap::from([(
                "serverbox.cleanup".into(),
                make("serverbox.cleanup", "1.1.0", Source::Bundled, Some("serverbox-plugin-mldsa87-2026"), None),
            )]),
            BTreeMap::from([(
                "serverbox.cleanup".into(),
                make("serverbox.cleanup", "2.0.0", Source::Store, Some("serverbox-plugin-mldsa87-2026"), Some(official_url)),
            )]),
        );
        let picked = select_first_party_offer(&official_catalog, "serverbox.cleanup", Some("serverbox-plugin-mldsa87-2026"), &extra_sources).unwrap();
        assert_eq!(picked.source, Source::Store);
        assert_eq!(picked.repo.as_deref(), Some(official_url));
    }

    #[test]
    fn ticket_message_binds_owner_password_generation() {
        let m1 = ticket_message("serverbox.cleanup", "abc", 1_700_000_000_000, 1_700_043_200);
        let m2 = ticket_message("serverbox.cleanup", "abc", 1_700_000_001_000, 1_700_043_200);
        assert_ne!(m1, m2);
    }

    #[test]
    fn same_publisher_keeps_settings_across_first_party_key_rotation_only() {
        let active = Origin { version: "2.0.0", signed_by: Some("serverbox-plugin-mldsa87-2026"), publisher_key: None };
        let retired = Origin { version: "1.0.0", signed_by: Some("serverbox-2026"), publisher_key: None };
        let unsigned = Origin { version: "1.0.0", signed_by: None, publisher_key: None };
        let community = Origin { version: "1.0.0", signed_by: None, publisher_key: Some("mldsa87:abc") };

        assert!(same_publisher(active, retired), "retired first-party key rotating to active keeps settings");
        assert!(same_publisher(active, active));
        assert!(same_publisher(unsigned, unsigned));
        assert!(same_publisher(community, community));
        assert!(!same_publisher(active, unsigned), "unsigned to signed must forget settings");
        assert!(!same_publisher(community, unsigned), "unsigned to community signed must forget settings");
        assert!(!same_publisher(active, community), "community to first-party must forget settings");
        // Rollback eligibility stays stricter: never roll back to a retired key.
        assert!(!replaces(active.signed_by, retired.signed_by));
    }
}
