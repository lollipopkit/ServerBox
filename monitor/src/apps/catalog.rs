//! The desk app packages this agent offers to install (`store/desk/*.fsba`):
//! the ones it ships, so an agent with no network offers them, and each
//! repository of the store's, read with the web apps' catalog
//! (`stacks::catalog`) and kept in `<stacks>/.desk-catalog/` so an agent
//! that cannot reach them keeps what it last read. One id, one package: the
//! newer of the store's and the shipped one by version (the store's when
//! they are the same or either is not a version), so an agent upgraded
//! before the store is, or offline with an older cache, offers what it
//! ships.
//!
//! Every package is read as an upload is (`api::apps::read_package`:
//! checks and signature); installing one is uploading it, so it waits for
//! approval like any other.

use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, RwLock};

use serde::Serialize;
use sha2::{Digest, Sha256};

use crate::api::apps::{Manifest, Package, Refusal, read_package};
use crate::utils::lock::RwLockExt;

/// Primary CDN index for first-party Wasm plugins (`.fsba`), shared with the
/// Flutter App.
pub const PLUGIN_CATALOG_URL: &str = "https://serverbox.lollipopkit.com/plugins/index.json";
pub const MAX_PLUGIN_INDEX_BYTES: usize = 2 * 1024 * 1024;
pub const MAX_PLUGIN_PACKAGE_BYTES: usize = 8 * 1024 * 1024;
pub const MAX_PLUGIN_CATALOG_TOTAL_BYTES: usize = 64 * 1024 * 1024;
const MAX_PLUGIN_INDEX_ENTRIES: usize = 200;
const MAX_SOURCE_BYTES: usize = 4096;

fn read_file_bounded(path: &Path, max_bytes: usize) -> std::io::Result<Vec<u8>> {
    use std::io::Read;
    let file = std::fs::File::open(path)?;
    let mut buf = Vec::new();
    file.take((max_bytes as u64).saturating_add(1)).read_to_end(&mut buf)?;
    if buf.len() > max_bytes {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "tooLarge"));
    }
    Ok(buf)
}

/// One validated plugin entry parsed from a static `index.json` catalog.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginIndexEntry {
    pub id: String,
    pub version: String,
    pub download_url: String,
    pub blake3: Option<String>,
    // TODO(#2369): remove legacy sha256 once older catalogs drop sha256.
    pub sha256: Option<String>,
    pub signed_by: Option<String>,
    pub icon_url: Option<String>,
    pub icon_blake3: Option<String>,
    // TODO(#2369): remove legacy icon_sha256 once older catalogs drop iconSha256.
    pub icon_sha256: Option<String>,
}

/// Parses a static plugin catalog JSON index (`{"plugins": [...]}` /
/// `{"apps": [...]}` / `[...]`), resolving relative `.fsba` URLs against
/// [base_url] and rejecting malformed IDs, invalid SHA-256 digests, and
/// `https -> http` download downgrades.
///
/// An explicitly empty array yields `Ok(vec![])`; a non-empty array whose rows
/// all fail validation yields `Err(...)` so callers can fail over to a healthy
/// fallback mirror instead of clearing their cache.
pub fn parse_plugin_index(bytes: &[u8], base_url: &url::Url) -> Result<Vec<PluginIndexEntry>, String> {
    let val: serde_json::Value = serde_json::from_slice(bytes).map_err(|e| format!("invalid catalog json: {e}"))?;
    let items = match &val {
        serde_json::Value::Array(arr) => arr,
        serde_json::Value::Object(map) => map
            .get("plugins")
            .or_else(|| map.get("apps"))
            .and_then(|v| v.as_array())
            .ok_or_else(|| "catalog json missing plugins array".to_string())?,
        _ => return Err("invalid catalog json shape".to_string()),
    };
    let mut out = Vec::new();
    let mut seen = BTreeSet::new();
    let mut valid_seen = 0usize;
    for item in items {
        if out.len() >= MAX_PLUGIN_INDEX_ENTRIES {
            break;
        }
        let Some(obj) = item.as_object() else { continue };
        let Some(id) = obj.get("id").and_then(|v| v.as_str()).map(str::trim) else { continue };
        if !crate::core::app_id::valid(id) {
            continue;
        }
        let Some(version) = obj.get("version").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) else {
            continue;
        };
        let manifest_obj = obj.get("manifest").and_then(|v| v.as_object());
        let raw_hosts = obj
            .get("hosts")
            .filter(|v| !v.is_null())
            .or_else(|| manifest_obj.and_then(|m| m.get("hosts")).filter(|v| !v.is_null()));
        let hosts = match raw_hosts {
            None | Some(serde_json::Value::Null) => Vec::new(),
            Some(serde_json::Value::Array(arr)) => {
                let Some(parsed) = arr.iter().map(|v| v.as_str().map(str::to_string)).collect::<Option<Vec<_>>>() else {
                    continue;
                };
                if sbm_app_runtime::package::validate_hosts(&parsed).is_err() {
                    continue;
                }
                parsed
            }
            Some(_) => continue,
        };
        let host_versions = |field: &str| -> Option<std::collections::BTreeMap<String, String>> {
            let value = obj
                .get(field)
                .filter(|v| !v.is_null())
                .or_else(|| manifest_obj.and_then(|m| m.get(field)).filter(|v| !v.is_null()));
            match value {
                None => Some(Default::default()),
                Some(v) => serde_json::from_value(v.clone()).ok(),
            }
        };
        let (Some(min_host), Some(max_host)) = (host_versions("minHostVersion"), host_versions("maxHostVersion")) else {
            continue;
        };
        if sbm_app_runtime::package::validate_host_versions(&min_host, &max_host).is_err() {
            continue;
        }
        let kind = obj
            .get("kind")
            .or_else(|| manifest_obj.and_then(|m| m.get("kind")))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("wasm");
        let blake3 = match obj.get("blake3") {
            None | Some(serde_json::Value::Null) => None,
            Some(serde_json::Value::String(raw)) => {
                let norm = raw.trim().to_ascii_lowercase();
                if norm.len() != 64 || !norm.bytes().all(|b| b.is_ascii_hexdigit()) {
                    continue;
                }
                Some(norm)
            }
            Some(_) => continue,
        };
        let sha256 = match obj.get("sha256") {
            None | Some(serde_json::Value::Null) => None,
            Some(serde_json::Value::String(raw)) => {
                let norm = raw.trim().to_ascii_lowercase();
                if norm.len() != 64 || !norm.bytes().all(|b| b.is_ascii_hexdigit()) {
                    continue;
                }
                Some(norm)
            }
            Some(_) => continue,
        };
        let signed_by = obj
            .get("signedBy")
            .and_then(|v| v.as_str())
            .or_else(|| obj.get("signed_by").and_then(|v| v.as_str()))
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let parse_url_field = |key: &str| -> Result<Option<&str>, ()> {
            match obj.get(key) {
                None | Some(serde_json::Value::Null) => Ok(None),
                Some(serde_json::Value::String(s)) => {
                    let trimmed = s.trim();
                    Ok((!trimmed.is_empty()).then_some(trimmed))
                }
                Some(_) => Err(()),
            }
        };
        let Ok(url_field) = parse_url_field("url") else { continue };
        let Ok(download_url_field) = parse_url_field("downloadUrl") else { continue };
        let raw_url = url_field.or(download_url_field);
        let fallback_rel = format!("{id}.fsba");
        let Ok(resolved) = base_url.join(raw_url.unwrap_or(&fallback_rel)) else { continue };
        if !matches!(resolved.scheme(), "http" | "https") || resolved.host_str().is_none() {
            continue;
        }
        if base_url.scheme() == "https" && resolved.scheme() != "https" {
            continue;
        }
        let icon_url = match parse_url_field("iconUrl") {
            Ok(Some(raw_icon)) => base_url
                .join(raw_icon)
                .ok()
                .filter(|u| u.scheme() == "https" && u.host_str().is_some() && u.username().is_empty() && u.password().is_none())
                .map(|u| u.to_string()),
            _ => None,
        };
        let icon_blake3 = match obj.get("iconBlake3") {
            Some(serde_json::Value::String(raw)) => {
                let norm = raw.trim().to_ascii_lowercase();
                (norm.len() == 64 && norm.bytes().all(|b| b.is_ascii_hexdigit())).then_some(norm)
            }
            _ => None,
        };
        let icon_sha256 = match obj.get("iconSha256") {
            Some(serde_json::Value::String(raw)) => {
                let norm = raw.trim().to_ascii_lowercase();
                (norm.len() == 64 && norm.bytes().all(|b| b.is_ascii_hexdigit())).then_some(norm)
            }
            _ => None,
        };
        valid_seen += 1;
        if !sbm_app_runtime::package::supports_host(&hosts, kind, "monitor")
            || sbm_app_runtime::package::check_host_version(&min_host, &max_host, super::host()).is_err()
        {
            continue;
        }
        if seen.insert(id.to_string()) {
            out.push(PluginIndexEntry {
                id: id.to_string(),
                version: version.to_string(),
                download_url: resolved.to_string(),
                blake3,
                sha256,
                signed_by,
                icon_url,
                icon_blake3,
                icon_sha256,
            });
        }
    }
    if !items.is_empty() && valid_seen == 0 {
        return Err("catalog contains no valid plugin entries".to_string());
    }
    Ok(out)
}

/// The `revocations` of an index, as the JSON `revocation::Revocations` reads.
pub fn revocations_in(index: &[u8]) -> Option<String> {
    let index: serde_json::Value = serde_json::from_slice(index).ok()?;
    index.get("revocations").filter(|r| r.is_object()).map(serde_json::Value::to_string)
}

/// Returns true when [bytes]'s lowercase BLAKE3 hex equals [expected].
pub fn verify_blake3(bytes: &[u8], expected: &str) -> bool {
    blake3::hash(bytes).to_hex().as_str().eq_ignore_ascii_case(expected)
}

/// Returns true when [bytes]'s lowercase SHA-256 hex equals [expected].
// TODO(#2369): remove legacy verify_sha256 once older catalogs drop sha256.
pub fn verify_sha256(bytes: &[u8], expected: &str) -> bool {
    hex::encode(Sha256::digest(bytes)).eq_ignore_ascii_case(expected)
}

macro_rules! desk {
    ($($id:literal),+ $(,)?) => {
        &[$(($id, include_bytes!(concat!("../../../store/desk/", $id, ".fsba")))),+]
    };
}

/// The shipped packages, by app id. A test holds this list equal to
/// `store/desk/`.
const BUNDLED: &[(&str, &[u8])] = desk!["serverbox.agent_tools", "serverbox.cleanup", "serverbox.inference", "serverbox.kernel", "serverbox.proxy", "serverbox.tailscale", "serverbox.ubuntu_pro"];

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Source {
    Bundled,
    Store,
}

/// A [`Package`] without its files.
#[derive(Debug, Clone)]
pub struct Listing {
    pub manifest: Manifest,
    pub sha256: String,
    pub signed_by: Option<&'static str>,
    pub publisher_key: Option<String>,
}

impl From<Package> for Listing {
    fn from(p: Package) -> Self {
        Self { manifest: p.manifest, sha256: p.sha256, signed_by: p.signed_by, publisher_key: p.publisher_key }
    }
}

/// A package on offer, read and checked once and kept as it came: the twenty or
/// so are 20 MB unpacked, and one of them is installed now and then.
pub struct Offered {
    pub bytes: Cow<'static, [u8]>,
    pub package: Listing,
    pub source: Source,
    /// The repository's address, for a store package.
    pub repo: Option<String>,
}

impl Offered {
    /// The package whole, to install it.
    pub fn unpack(&self) -> Result<Package, Refusal> {
        read_package(&self.bytes)
    }
}

/// [bytes] as [repo] offers them; [known] has what was read before, and is not
/// read again where it is the same.
fn store_offer(id: &str, bytes: Cow<'_, [u8]>, repo: Option<String>, known: &[Option<&Arc<Offered>>]) -> Result<Arc<Offered>, String> {
    if let Some(same) = known.iter().flatten().find(|o| *o.bytes == *bytes) {
        if same.source == Source::Store && same.repo == repo {
            return Ok(Arc::clone(same));
        }
        return Ok(Arc::new(Offered { bytes: same.bytes.clone(), package: same.package.clone(), source: Source::Store, repo }));
    }
    let package = read_package(&bytes).map_err(|e| e.error.to_string())?;
    if package.manifest.id() != id {
        return Err(format!("it names {}", package.manifest.id()));
    }
    Ok(Arc::new(Offered { bytes: Cow::Owned(bytes.into_owned()), package: package.into(), source: Source::Store, repo }))
}

static SHIPPED: LazyLock<BTreeMap<String, Arc<Offered>>> = LazyLock::new(|| {
    BUNDLED
        .iter()
        .filter_map(|(id, bytes)| match read_package(bytes) {
            Ok(package) if package.manifest.id() == *id => {
                Some((id.to_string(), Arc::new(Offered { bytes: Cow::Borrowed(*bytes), package: package.into(), source: Source::Bundled, repo: None })))
            }
            Ok(p) => {
                tracing::error!("shipped desk app {id} names {}", p.manifest.id());
                None
            }
            Err(e) => {
                tracing::error!("shipped desk app {id}: {}", e.error);
                None
            }
        })
        .collect()
});

/// A repository's address and its `(path, bytes)` files, or `Err` when it
/// could not be read.
pub type RepoFiles = (String, Result<Vec<(String, Vec<u8>)>, ()>);

/// Local directories scanned for built `.fsba` plugin bundles in priority
/// order (highest first): `SBM_PLUGINS_DIR`, `<exe_dir>/plugins`, and (in
/// non-test debug builds only) `assets/plugins`.
fn local_bundled_dirs() -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    if let Some(raw) = crate::core::config::env_var("SBM_PLUGINS_DIR") {
        let p = PathBuf::from(raw.trim());
        if p.is_dir() {
            dirs.push(p);
        }
    }
    if let Ok(exe) = std::env::current_exe()
        && let Some(parent) = exe.parent()
    {
        let beside = parent.join("plugins");
        if beside.is_dir() && !dirs.contains(&beside) {
            dirs.push(beside);
        }
    }
    #[cfg(all(debug_assertions, not(test)))]
    {
        let dev_assets = Path::new(env!("CARGO_MANIFEST_DIR")).join("../assets/plugins");
        if dev_assets.is_dir() && !dirs.contains(&dev_assets) {
            dirs.push(dev_assets);
        }
    }
    dirs
}

/// Picks `override_pkg` over `existing` when `override_pkg` has the same or
/// newer semver version (so local `SBM_PLUGINS_DIR` rebuilds override shipped
/// packages without allowing an older local bundle to downgrade a newer one).
fn prefer_override(existing: Option<&Arc<Offered>>, override_pkg: Arc<Offered>) -> Arc<Offered> {
    let Some(cur) = existing else {
        return override_pkg;
    };
    let version = |o: &Offered| semver::Version::parse(&o.package.manifest.version).ok();
    match (version(cur), version(&override_pkg)) {
        (Some(cv), Some(ov)) if ov < cv => cur.clone(),
        _ => override_pkg,
    }
}

fn read_local_bundled_dir(dir: &Path, out: &mut BTreeMap<String, Arc<Offered>>) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(id) = path
            .file_name()
            .and_then(|n| n.to_str())
            .and_then(|n| n.strip_suffix(".fsba"))
            .map(str::to_owned)
        else {
            continue;
        };
        if id.starts_with("example.") {
            continue;
        }
        match read_file_bounded(&path, crate::api::apps::MAX_PACKAGE_BYTES)
            .map_err(|e| e.to_string())
            .and_then(|b| read_package(&b).map(|p| (b, p)).map_err(|e| e.error.to_string()))
        {
            Ok((bytes, package)) if package.manifest.id() == id => {
                let candidate = Arc::new(Offered { bytes: bytes.into(), package: package.into(), source: Source::Bundled, repo: None });
                let picked = prefer_override(out.get(&id), candidate);
                out.insert(id, picked);
            }
            Ok(_) => tracing::warn!("bundled plugins: {} does not match {id}", path.display()),
            Err(e) => tracing::warn!("bundled plugins: {}: {e}", path.display()),
        }
    }
}

pub struct DeskCatalog {
    cache: PathBuf,
    bundled: BTreeMap<String, Arc<Offered>>,
    store: RwLock<BTreeMap<String, Arc<Offered>>>,
    /// Serializes read-modify-write + cache persistence across incremental
    /// official, repository, and extra-source catalog updates.
    write_lock: std::sync::Mutex<()>,
    /// Set whenever a cache write fails so the next refresh performs a full
    /// reconciliation even if no in-memory IDs changed.
    cache_dirty: std::sync::atomic::AtomicBool,
    /// The `revocations` of the official index's copies, as read and not yet
    /// checked (`api::apps::apply_revocations`).
    pub revocations: std::sync::Mutex<Vec<String>>,
}

impl DeskCatalog {
    /// The store's packages as cached in [cache], merged with shipped and local
    /// bundled `.fsba` packages.
    pub fn new(cache: PathBuf) -> Self {
        let mut bundled = SHIPPED.clone();
        // Iterate lowest-to-highest priority so higher-priority local dirs
        // (e.g. `SBM_PLUGINS_DIR`) override same-version shipped packages.
        for dir in local_bundled_dirs().into_iter().rev() {
            read_local_bundled_dir(&dir, &mut bundled);
        }
        // After them: most of the store's are the same, and are not kept twice.
        let store = read_cache(&cache, &bundled);
        Self {
            cache,
            bundled,
            store: RwLock::new(store),
            write_lock: std::sync::Mutex::new(()),
            cache_dirty: std::sync::atomic::AtomicBool::new(false),
            revocations: std::sync::Mutex::default(),
        }
    }

    #[cfg(test)]
    pub(crate) fn for_test(
        bundled: BTreeMap<String, Arc<Offered>>,
        store: BTreeMap<String, Arc<Offered>>,
    ) -> Self {
        Self {
            cache: PathBuf::new(),
            bundled,
            store: RwLock::new(store),
            write_lock: std::sync::Mutex::new(()),
            cache_dirty: std::sync::atomic::AtomicBool::new(false),
            revocations: std::sync::Mutex::default(),
        }
    }

    pub fn get(&self, id: &str) -> Option<Arc<Offered>> {
        newer(self.store.read_locked().get(id), self.bundled.get(id))
    }

    /// The package offered to replace an installed copy of [id] signed by
    /// [installed_signer] (`None` when not installed or unsigned): the newer
    /// of the packages that copy accepts, else [`Self::get`]'s, which a
    /// replacement then refuses as a publisher change.
    pub fn resolve(&self, id: &str, installed_signer: Option<&str>) -> Option<Arc<Offered>> {
        let store = self.store.read_locked();
        let (s, b) = (store.get(id), self.bundled.get(id));
        let accepted = |o: &&Arc<Offered>| replaces(installed_signer, o.package.signed_by);
        newer(s.filter(accepted), b.filter(accepted)).or_else(|| newer(s, b))
    }

    /// Every id on offer, sorted.
    pub fn ids(&self) -> Vec<String> {
        let store = self.store.read_locked();
        let mut ids: Vec<String> = store.keys().chain(self.bundled.keys()).cloned().collect();
        ids.sort();
        ids.dedup();
        ids
    }

    pub fn bundled(&self, id: &str) -> Option<Arc<Offered>> {
        self.bundled.get(id).cloned()
    }

    /// Returns cached raw `.fsba` bytes for [id] if the cached store package
    /// already matches [expected_blake3], avoiding redundant downloads.
    pub fn cached_bytes_if_blake3(&self, id: &str, expected_blake3: &str) -> Option<Vec<u8>> {
        let store = self.store.read_locked();
        store
            .get(id)
            .filter(|o| verify_blake3(&o.bytes, expected_blake3))
            .map(|o| o.bytes.to_vec())
    }

    /// Returns cached raw `.fsba` bytes for [id] if the cached store package
    /// already matches [expected_sha256], avoiding redundant downloads.
    // TODO(#2369): remove legacy cached_bytes_if_sha once older catalogs drop sha256.
    pub fn cached_bytes_if_sha(&self, id: &str, expected_sha256: &str) -> Option<Vec<u8>> {
        let store = self.store.read_locked();
        store
            .get(id)
            .filter(|o| o.package.sha256.eq_ignore_ascii_case(expected_sha256))
            .map(|o| o.bytes.to_vec())
    }

    /// Returns cached raw `.fsba` bytes for [id] if present in the store cache
    /// from [repo].
    pub fn cached_bytes_from_repo(&self, id: &str, repo: &str) -> Option<Vec<u8>> {
        self.store
            .read_locked()
            .get(id)
            .filter(|o| o.repo.as_deref() == Some(repo))
            .map(|o| o.bytes.to_vec())
    }

    /// The repositories' packages as just read: [read] each repository's
    /// address and its files, or `Err` for one that could not be read, whose
    /// packages stay as they were.
    pub fn replace(&self, read: &[RepoFiles]) {
        let _guard = self.write_lock.lock().unwrap_or_else(|e| e.into_inner());
        let previous = self.store.read_locked().clone();
        let mut next: BTreeMap<String, Arc<Offered>> = BTreeMap::new();
        for (address, files) in read {
            match files {
                Ok(files) => {
                    for (id, offered) in self.packages_in(address, files) {
                        // First repository wins unless it was unsigned and a
                        // later repository provides a first-party signed package.
                        match next.get(&id) {
                            None => {
                                next.insert(id, offered);
                            }
                            Some(cur) if cur.package.signed_by.is_none() && offered.package.signed_by.is_some() => {
                                next.insert(id, offered);
                            }
                            Some(_) => {}
                        }
                    }
                }
                Err(()) => {
                    for (id, o) in previous.iter().filter(|(_, o)| o.repo.as_deref() == Some(address)) {
                        match next.get(id) {
                            None => {
                                next.insert(id.clone(), o.clone());
                            }
                            Some(cur) if cur.package.signed_by.is_none() && o.package.signed_by.is_some() => {
                                next.insert(id.clone(), o.clone());
                            }
                            Some(_) => {}
                        }
                    }
                }
            }
        }
        match write_cache(&self.cache, &next) {
            Ok(()) => self.cache_dirty.store(false, std::sync::atomic::Ordering::Release),
            Err(e) => {
                self.cache_dirty.store(true, std::sync::atomic::Ordering::Release);
                tracing::warn!("desk app catalog: keeping it in {}: {e}", self.cache.display());
            }
        }
        *self.store.write_locked() = next;
    }

    fn persist_and_store(
        &self,
        next: BTreeMap<String, Arc<Offered>>,
        updated: &[String],
        removed: &[String],
    ) {
        let changed = !updated.is_empty() || !removed.is_empty();
        let dirty = self.cache_dirty.load(std::sync::atomic::Ordering::Acquire);
        if !changed && !dirty {
            return;
        }
        let res = if dirty {
            write_cache(&self.cache, &next)
        } else {
            write_cache_delta(&self.cache, &next, updated, removed)
        };
        match res {
            Ok(()) => self.cache_dirty.store(false, std::sync::atomic::Ordering::Release),
            Err(e) => {
                self.cache_dirty.store(true, std::sync::atomic::Ordering::Release);
                tracing::warn!("desk app catalog: keeping it in {}: {e}", self.cache.display());
            }
        }
        if changed {
            *self.store.write_locked() = next;
        }
    }

    /// Incrementally applies a single repository's packages according to
    /// [priority] (earlier addresses take precedence, and signed packages
    /// always beat unsigned ones). Returns package IDs removed because
    /// [address] stopped listing them. When [still_allowed] returns false, the
    /// update is skipped without mutating store or cache.
    pub fn apply_repo_if(
        &self,
        address: &str,
        files: &Result<Vec<(String, Vec<u8>)>, ()>,
        priority: &[String],
        still_allowed: impl FnOnce() -> bool,
    ) -> Vec<String> {
        let Ok(files) = files else { return Vec::new() };
        let _guard = self.write_lock.lock().unwrap_or_else(|e| e.into_inner());
        if !still_allowed() {
            return Vec::new();
        }
        let rank_of = |repo: Option<&str>| {
            repo.and_then(|r| priority.iter().position(|p| p == r)).unwrap_or(priority.len())
        };
        let incoming = self.packages_in(address, files);
        let incoming_ids: BTreeSet<&str> = incoming.keys().map(String::as_str).collect();
        let mut next = self.store.read_locked().clone();
        let mut removed = Vec::new();
        next.retain(|id, o| {
            let keep = o.repo.as_deref() != Some(address) || incoming_ids.contains(id.as_str());
            if !keep {
                removed.push(id.clone());
            }
            keep
        });
        let mut updated = Vec::new();
        let new_rank = rank_of(Some(address));
        for (id, offered) in incoming {
            let replace = match next.get(&id) {
                None => true,
                Some(cur) if cur.repo.as_deref() == Some(address) => {
                    cur.package.sha256 != offered.package.sha256
                        || cur.package.signed_by != offered.package.signed_by
                }
                Some(cur) => {
                    let cur_signed = cur.package.signed_by.is_some();
                    let new_signed = offered.package.signed_by.is_some();
                    (!cur_signed && new_signed)
                        || (cur_signed == new_signed && new_rank < rank_of(cur.repo.as_deref()))
                }
            };
            if replace {
                updated.push(id.clone());
                next.insert(id, offered);
            }
        }
        self.persist_and_store(next, &updated, &removed);
        removed
    }

    /// A repository's `desk/<id>.fsba` files, each read whole; one that is
    /// wrong is left out and said so.
    fn packages_in(&self, address: &str, files: &[(String, Vec<u8>)]) -> BTreeMap<String, Arc<Offered>> {
        let known = self.store.read_locked().clone();
        let mut out = BTreeMap::new();
        for (path, bytes) in files {
            let Some(id) = path.strip_prefix("desk/").and_then(|n| n.strip_suffix(".fsba")).filter(|n| !n.contains('/')) else { continue };
            match store_offer(id, Cow::Borrowed(bytes.as_slice()), Some(address.to_string()), &[known.get(id), self.bundled.get(id)]) {
                Ok(offered) => {
                    out.insert(id.to_string(), offered);
                }
                Err(e) => tracing::warn!("desk app catalog: {path}: {e}"),
            }
        }
        out
    }

    /// Re-offers retained lower-priority candidates (e.g. from `repos.toml`)
    /// without removing sibling packages owned by the same repository.
    pub fn restore_candidates_if(
        &self,
        candidates: &[(String, String, Vec<u8>)],
        priority: &[String],
        still_allowed: impl FnOnce() -> bool,
    ) {
        if candidates.is_empty() {
            return;
        }
        let _guard = self.write_lock.lock().unwrap_or_else(|e| e.into_inner());
        if !still_allowed() {
            return;
        }
        let rank_of = |repo: Option<&str>| {
            repo.and_then(|r| priority.iter().position(|p| p == r)).unwrap_or(priority.len())
        };
        let mut next = self.store.read_locked().clone();
        let mut updated = Vec::new();
        for (id, repo_addr, bytes) in candidates {
            let Ok(offered) = store_offer(id, Cow::Borrowed(bytes.as_slice()), Some(repo_addr.clone()), &[next.get(id), self.bundled.get(id)]) else {
                continue;
            };
            let package = &offered.package;
            let new_rank = rank_of(Some(repo_addr.as_str()));
            let replace = match next.get(id) {
                None => true,
                Some(cur) if cur.repo.as_deref() == Some(repo_addr.as_str()) => {
                    cur.package.sha256 != package.sha256
                        || cur.package.signed_by != package.signed_by
                }
                Some(cur) => {
                    let cur_signed = cur.package.signed_by.is_some();
                    let new_signed = package.signed_by.is_some();
                    (!cur_signed && new_signed)
                        || (cur_signed == new_signed && new_rank < rank_of(cur.repo.as_deref()))
                }
            };
            if replace {
                updated.push(id.clone());
                next.insert(id.clone(), offered);
            }
        }
        self.persist_and_store(next, &updated, &[]);
    }

    /// Removes cached packages whose source repository is not in [allowed].
    pub fn prune_repos(&self, allowed: &BTreeSet<String>) {
        let _guard = self.write_lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut next = self.store.read_locked().clone();
        let mut removed = Vec::new();
        next.retain(|id, o| {
            let keep = o.repo.as_deref().is_some_and(|r| allowed.contains(r));
            if !keep {
                removed.push(id.clone());
            }
            keep
        });
        self.persist_and_store(next, &[], &removed);
    }
}

/// Whether [o] is a trusted local bundled first-party package (signed with a
/// first-party key).
fn is_first_party_bundled(o: &Offered) -> bool {
    o.source == Source::Bundled && o.package.signed_by.is_some()
}

/// Whether a package with [signer] may replace one installed with
/// [installed_signer]: same signer or one-way `unsigned -> signed`.
pub fn replaces(installed_signer: Option<&str>, signer: Option<&str>) -> bool {
    crate::apps::sign::replaces(installed_signer, signer)
}

/// The store's package, unless the shipped one is a newer version or an
/// unsigned remote store package would shadow a trusted bundled first-party
/// package.
fn newer(store: Option<&Arc<Offered>>, shipped: Option<&Arc<Offered>>) -> Option<Arc<Offered>> {
    match (store, shipped) {
        (Some(s), Some(b)) => {
            if is_first_party_bundled(b) && s.package.signed_by.is_none() {
                return Some(b.clone());
            }
            let version = |o: &Offered| semver::Version::parse(&o.package.manifest.version).ok();
            match (version(s), version(b)) {
                (Some(sv), Some(bv)) if bv > sv => Some(b.clone()),
                _ => Some(s.clone()),
            }
        }
        (s, b) => s.or(b).cloned(),
    }
}

const SOURCE_SUFFIX: &str = ".source";

fn read_cache(cache: &Path, bundled: &BTreeMap<String, Arc<Offered>>) -> BTreeMap<String, Arc<Offered>> {
    let mut out = BTreeMap::new();
    let Ok(entries) = std::fs::read_dir(cache) else { return out };
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(id) = path.file_name().and_then(|n| n.to_str()).and_then(|n| n.strip_suffix(".fsba")).map(str::to_owned) else { continue };
        let repo = read_file_bounded(&cache.join(format!("{id}{SOURCE_SUFFIX}")), MAX_SOURCE_BYTES)
            .ok()
            .and_then(|b| String::from_utf8(b).ok())
            .map(|s| s.trim().to_string());
        match read_file_bounded(&path, crate::api::apps::MAX_PACKAGE_BYTES)
            .map_err(|e| e.to_string())
            .and_then(|bytes| store_offer(&id, Cow::Owned(bytes), repo, &[bundled.get(&id)]))
        {
            Ok(offered) => {
                out.insert(id, offered);
            }
            Err(e) => tracing::warn!("desk app catalog: {}: {e}", path.display()),
        }
    }
    out
}

fn write_cache_entry(cache: &Path, id: &str, o: &Offered) -> std::io::Result<()> {
    let staged = cache.join(format!(".{id}.part"));
    std::fs::write(&staged, &o.bytes)?;
    std::fs::rename(&staged, cache.join(format!("{id}.fsba")))?;
    let staged_source = cache.join(format!(".{id}{SOURCE_SUFFIX}.part"));
    std::fs::write(&staged_source, o.repo.as_deref().unwrap_or_default())?;
    std::fs::rename(&staged_source, cache.join(format!("{id}{SOURCE_SUFFIX}")))?;
    Ok(())
}

fn remove_if_present(path: &Path) -> std::io::Result<()> {
    match std::fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e),
    }
}

fn write_cache_delta(
    cache: &Path,
    entries: &BTreeMap<String, Arc<Offered>>,
    updated: &[String],
    removed: &[String],
) -> std::io::Result<()> {
    std::fs::create_dir_all(cache)?;
    for id in updated {
        if let Some(o) = entries.get(id) {
            write_cache_entry(cache, id, o)?;
        }
    }
    for id in removed {
        remove_if_present(&cache.join(format!("{id}.fsba")))?;
        remove_if_present(&cache.join(format!("{id}{SOURCE_SUFFIX}")))?;
    }
    Ok(())
}

/// [entries] into [cache], each written aside and renamed; the packages no
/// longer offered removed.
fn write_cache(cache: &Path, entries: &BTreeMap<String, Arc<Offered>>) -> std::io::Result<()> {
    std::fs::create_dir_all(cache)?;
    for (id, o) in entries {
        write_cache_entry(cache, id, o)?;
    }
    for entry in std::fs::read_dir(cache)?.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        let id = name.strip_suffix(".fsba").or_else(|| name.strip_suffix(SOURCE_SUFFIX)).unwrap_or(&name);
        if !entries.contains_key(id) {
            remove_if_present(&entry.path())?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn offered(version: &str, source: Source) -> Arc<Offered> {
        let (_, bytes) = BUNDLED.iter().find(|(id, _)| *id == "serverbox.cleanup").unwrap();
        let mut package = read_package(bytes).unwrap();
        package.manifest.version = version.into();
        Arc::new(Offered { bytes: Cow::Borrowed(*bytes), package: package.into(), source, repo: None })
    }

    #[test]
    fn the_newer_of_the_store_and_the_shipped_package_is_offered() {
        let pick = |s: &str, b: &str| newer(Some(&offered(s, Source::Store)), Some(&offered(b, Source::Bundled))).unwrap().source;
        assert_eq!(pick("1.0.0", "1.1.0"), Source::Bundled);
        assert_eq!(pick("1.2.0", "1.1.0"), Source::Store);
        assert_eq!(pick("1.1.0", "1.1.0"), Source::Store);
        assert_eq!(pick("x", "1.1.0"), Source::Store);
        assert_eq!(newer(None, Some(&offered("1.0.0", Source::Bundled))).unwrap().source, Source::Bundled);
    }

    #[test]
    fn an_offer_unpacks_to_what_was_read() {
        for (id, bytes) in BUNDLED {
            let offered = &SHIPPED[*id];
            assert!(matches!(offered.bytes, Cow::Borrowed(_)), "{id} is in the program already");
            let whole = offered.unpack().unwrap();
            assert_eq!(whole.sha256, offered.package.sha256);
            assert_eq!(whole.sha256, read_package(bytes).unwrap().sha256);
            assert!(whole.files.contains_key("manifest.json"));
        }
    }

    #[test]
    fn a_package_that_did_not_change_is_not_read_again() {
        let dir = tempfile::tempdir().unwrap();
        let catalog = DeskCatalog::new(dir.path().join("cache"));
        let (id, shipped) = BUNDLED[0];
        let files = vec![(format!("desk/{id}.fsba"), shipped.to_vec())];
        let priority = ["https://a.example".to_string(), "https://b.example".to_string()];
        let in_store = |catalog: &DeskCatalog| catalog.store.read_locked().get(id).cloned().unwrap();

        catalog.apply_repo_if(&priority[0], &Ok(files.clone()), &priority, || true);
        let first = in_store(&catalog);
        assert_eq!((first.source, first.repo.as_deref()), (Source::Store, Some("https://a.example")));
        // The same bytes as the shipped one: not held twice.
        assert!(matches!(first.bytes, Cow::Borrowed(_)));

        let known = catalog.packages_in(&priority[0], &files);
        assert!(Arc::ptr_eq(&known[id], &first));
        let elsewhere = catalog.packages_in(&priority[1], &files);
        assert_eq!(elsewhere[id].repo.as_deref(), Some("https://b.example"));

        // And from the cache at the next start.
        let again = in_store(&DeskCatalog::new(dir.path().join("cache")));
        assert!(matches!(again.bytes, Cow::Borrowed(_)));
        assert_eq!(again.repo.as_deref(), Some("https://a.example"));

        let mut wrong = files;
        wrong[0].0 = "desk/serverbox.other.fsba".into();
        assert!(catalog.packages_in(&priority[0], &wrong).is_empty());
    }

    #[test]
    fn unsigned_store_package_cannot_shadow_first_party_bundled() {
        let make = |version: &str, source: Source, signed_by: Option<&'static str>| {
            let (_, bytes) = BUNDLED.iter().find(|(id, _)| *id == "serverbox.cleanup").unwrap();
            let mut package = read_package(bytes).unwrap();
            package.manifest.publisher = "serverbox".into();
            package.manifest.version = version.into();
            package.signed_by = signed_by;
            Arc::new(Offered { bytes: Cow::Borrowed(*bytes), package: package.into(), source, repo: None })
        };
        let bundled = make("0.1.0", Source::Bundled, Some("serverbox-plugin-mldsa87-2026"));
        let unsigned_store = make("9.9.9", Source::Store, None);
        let signed_store = make("0.2.0", Source::Store, Some("serverbox-plugin-mldsa87-2026"));

        assert_eq!(newer(Some(&unsigned_store), Some(&bundled)).unwrap().source, Source::Bundled);
        assert_eq!(newer(Some(&signed_store), Some(&bundled)).unwrap().source, Source::Store);
    }

    #[test]
    fn the_installed_signer_decides_between_signed_store_and_unsigned_bundled() {
        let make = |version: &str, source: Source, signed_by: Option<&'static str>| {
            let mut package = offered(version, source).package.clone();
            package.signed_by = signed_by;
            Arc::new(Offered { bytes: Cow::Borrowed(&[]), package, source, repo: None })
        };
        let catalog = |store: Arc<Offered>, bundled: Arc<Offered>| DeskCatalog {
            cache: PathBuf::new(),
            bundled: BTreeMap::from([("serverbox.cleanup".to_string(), bundled)]),
            store: RwLock::new(BTreeMap::from([("serverbox.cleanup".to_string(), store)])),
            write_lock: std::sync::Mutex::new(()),
            cache_dirty: std::sync::atomic::AtomicBool::new(false),
            revocations: std::sync::Mutex::default(),
        };
        let pick = |c: &DeskCatalog, signer: Option<&str>| {
            let o = c.resolve("serverbox.cleanup", signer).unwrap();
            (o.source, o.package.manifest.version.clone())
        };
        let id = "serverbox.cleanup";

        // A newer unsigned bundled package wins unless a signed copy is installed.
        let c = catalog(make("1.0.0", Source::Store, Some("serverbox-plugin-mldsa87-2026")), make("2.0.0", Source::Bundled, None));
        assert_eq!(c.get(id).unwrap().source, Source::Bundled);
        assert_eq!(pick(&c, None), (Source::Bundled, "2.0.0".into()));
        assert_eq!(pick(&c, Some("serverbox-plugin-mldsa87-2026")), (Source::Store, "1.0.0".into()));
        // Nothing the installed key accepts: the newest, refused on install.
        assert_eq!(pick(&c, Some("other-key")), (Source::Bundled, "2.0.0".into()));

        // A newer signed store package wins either way.
        let c = catalog(make("3.0.0", Source::Store, Some("serverbox-plugin-mldsa87-2026")), make("2.0.0", Source::Bundled, None));
        assert_eq!(pick(&c, None), (Source::Store, "3.0.0".into()));
        assert_eq!(pick(&c, Some("serverbox-plugin-mldsa87-2026")), (Source::Store, "3.0.0".into()));

        assert!(replaces(None, None) && replaces(None, Some("k")) && replaces(Some("k"), Some("k")));
        assert!(!replaces(Some("k"), None) && !replaces(Some("k"), Some("j")));
    }

    #[test]
    fn parse_plugin_index_validates_entries_and_blocks_downgrades() {
        let base = url::Url::parse("https://serverbox.lollipopkit.com/plugins/index.json").unwrap();
        let sha = "a".repeat(64);
        let b3 = "b".repeat(64);
        let raw = serde_json::json!({
            "schema": 1,
            "plugins": [
                {
                    "id": "serverbox.gpu",
                    "version": "0.2.0",
                    "url": null,
                    "downloadUrl": "serverbox.gpu-0.2.0.fsba",
                    "blake3": b3,
                    "sha256": sha,
                    "signedBy": "serverbox-plugin-mldsa87-2026",
                    "iconUrl": "icons/serverbox.gpu-0.2.0.png",
                    "iconBlake3": b3,
                    "iconSha256": sha,
                },
                {
                    "id": "../bad",
                    "version": "1.0.0",
                    "url": "bad.fsba",
                },
                {
                    "id": "acme.downgrade",
                    "version": "1.0.0",
                    "url": "http://evil.example/a.fsba",
                },
                {
                    "id": "acme.badsha",
                    "version": "1.0.0",
                    "url": "badsha.fsba",
                    "sha256": "not-hex",
                },
                {
                    "id": "acme.badb3",
                    "version": "1.0.0",
                    "url": "badb3.fsba",
                    "blake3": "not-hex",
                },
                {
                    "id": "serverbox.gpu",
                    "version": "0.9.9",
                    "url": "dup.fsba",
                }
            ]
        });
        let entries = parse_plugin_index(raw.to_string().as_bytes(), &base).unwrap();
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].id, "serverbox.gpu");
        assert_eq!(entries[0].version, "0.2.0");
        assert_eq!(entries[0].download_url, "https://serverbox.lollipopkit.com/plugins/serverbox.gpu-0.2.0.fsba");
        assert_eq!(entries[0].blake3.as_deref(), Some(b3.as_str()));
        assert_eq!(entries[0].sha256.as_deref(), Some(sha.as_str()));
        assert_eq!(entries[0].signed_by.as_deref(), Some("serverbox-plugin-mldsa87-2026"));
        assert_eq!(
            entries[0].icon_url.as_deref(),
            Some("https://serverbox.lollipopkit.com/plugins/icons/serverbox.gpu-0.2.0.png")
        );
        assert_eq!(entries[0].icon_blake3.as_deref(), Some(b3.as_str()));
        assert_eq!(entries[0].icon_sha256.as_deref(), Some(sha.as_str()));
        assert!(verify_blake3(b"hello", &blake3::hash(b"hello").to_hex()));
        assert!(!verify_blake3(b"hello", &"0".repeat(64)));

        // Explicitly empty array is accepted, whereas a non-empty array with
        // all invalid entries returns Err so callers fail over to a fallback.
        assert!(parse_plugin_index(br#"{"plugins":[]}"#, &base).unwrap().is_empty());
        assert!(parse_plugin_index(br#"{"plugins":[{"id":"../bad","version":"1.0.0"}]}"#, &base).is_err());

        // Entries targeting only `app` are skipped without failing the index,
        // while unknown or malformed `hosts` entries are rejected.
        let hosts_raw = serde_json::json!({
            "plugins": [
                {"id": "acme.app_only", "version": "1.0.0", "hosts": ["app"]},
                {"id": "acme.dual", "version": "1.0.0", "hosts": null, "manifest": {"hosts": ["app", "monitor"]}},
                {"id": "acme.empty_kind", "version": "1.0.0", "kind": "  "},
                {"id": "acme.bad_host", "version": "1.0.0", "hosts": ["cli"]},
            ]
        });
        let host_entries = parse_plugin_index(hosts_raw.to_string().as_bytes(), &base).unwrap();
        assert_eq!(host_entries.iter().map(|e| e.id.as_str()).collect::<Vec<_>>(), vec!["acme.dual", "acme.empty_kind"]);
        assert!(parse_plugin_index(br#"{"plugins":[{"id":"acme.app_only","version":"1.0.0","hosts":["app"]}]}"#, &base).unwrap().is_empty());
        assert!(parse_plugin_index(br#"{"plugins":[{"id":"acme.bad","version":"1.0.0","hosts":["cli"]}]}"#, &base).is_err());

        // Non-string, non-null url / downloadUrl fields are rejected rather than falling back.
        let bad_urls = serde_json::json!({
            "plugins": [
                {"id": "acme.numurl", "version": "1.0.0", "url": 42},
                {"id": "acme.arrurl", "version": "1.0.0", "url": null, "downloadUrl": ["a.fsba"]},
            ]
        });
        assert!(parse_plugin_index(bad_urls.to_string().as_bytes(), &base).is_err());
    }

    #[test]
    fn read_file_bounded_rejects_oversized_files() {
        let tmp = tempfile::tempdir().unwrap();
        let file = tmp.path().join("sample.source");
        std::fs::write(&file, b"hello").unwrap();
        assert_eq!(read_file_bounded(&file, 5).unwrap(), b"hello");
        assert!(read_file_bounded(&file, 4).is_err());
    }

    #[test]
    fn prefer_override_replaces_same_or_older_but_does_not_downgrade() {
        let existing = offered("1.2.0", Source::Bundled);
        let same = offered("1.2.0", Source::Store);
        let newer_v = offered("1.3.0", Source::Store);
        let older = offered("1.1.0", Source::Store);
        assert_eq!(prefer_override(Some(&existing), same).source, Source::Store);
        assert_eq!(prefer_override(Some(&existing), newer_v).source, Source::Store);
        assert_eq!(prefer_override(Some(&existing), older).source, Source::Bundled);
    }

    #[test]
    fn apply_repo_if_respects_priority_signing_and_incremental_cache() {
        let tmp = tempfile::tempdir().unwrap();
        let cache = tmp.path().join(".desk-catalog");
        let desk = DeskCatalog::new(cache.clone());
        let cleanup_bytes = BUNDLED.iter().find(|(id, _)| *id == "serverbox.cleanup").unwrap().1.to_vec();
        let kernel_bytes = BUNDLED.iter().find(|(id, _)| *id == "serverbox.kernel").unwrap().1.to_vec();
        let r1 = "https://r1.example/index.json".to_string();
        let r2 = "https://r2.example/index.json".to_string();
        let priority = vec![r1.clone(), r2.clone()];

        // `still_allowed == false` skips store and cache mutation completely.
        desk.apply_repo_if(&r1, &Ok(vec![("desk/serverbox.cleanup.fsba".into(), cleanup_bytes.clone())]), &priority, || false);
        assert!(desk.store.read_locked().is_empty());
        assert!(!cache.join("serverbox.cleanup.fsba").exists());

        // Seed `r2` first, then `r1` (higher priority) takes ownership.
        desk.apply_repo_if(&r2, &Ok(vec![("desk/serverbox.cleanup.fsba".into(), cleanup_bytes.clone())]), &priority, || true);
        assert_eq!(desk.store.read_locked().get("serverbox.cleanup").unwrap().repo.as_deref(), Some(r2.as_str()));
        desk.apply_repo_if(&r1, &Ok(vec![("desk/serverbox.cleanup.fsba".into(), cleanup_bytes.clone())]), &priority, || true);
        assert_eq!(desk.store.read_locked().get("serverbox.cleanup").unwrap().repo.as_deref(), Some(r1.as_str()));

        // Lower-priority `r2` cannot override `r1` with same signing state.
        desk.apply_repo_if(
            &r2,
            &Ok(vec![
                ("desk/serverbox.cleanup.fsba".into(), cleanup_bytes.clone()),
                ("desk/serverbox.kernel.fsba".into(), kernel_bytes.clone()),
            ]),
            &priority,
            || true,
        );
        assert_eq!(desk.store.read_locked().get("serverbox.cleanup").unwrap().repo.as_deref(), Some(r1.as_str()));
        assert!(cache.join("serverbox.cleanup.fsba").exists());
        assert!(cache.join("serverbox.kernel.fsba").exists());

        // Same-repo removal drops only that package from store and disk cache.
        let removed = desk.apply_repo_if(&r1, &Ok(vec![]), &priority, || true);
        assert_eq!(removed, vec!["serverbox.cleanup".to_string()]);
        assert!(!desk.store.read_locked().contains_key("serverbox.cleanup"));
        assert!(!cache.join("serverbox.cleanup.fsba").exists());
        assert!(cache.join("serverbox.kernel.fsba").exists());

        // `restore_candidates_if` re-offers a dropped package without removing sibling repo entries.
        desk.restore_candidates_if(
            &[("serverbox.cleanup".into(), r2.clone(), cleanup_bytes.clone())],
            &priority,
            || true,
        );
        assert_eq!(desk.store.read_locked().get("serverbox.cleanup").unwrap().repo.as_deref(), Some(r2.as_str()));
        assert_eq!(desk.store.read_locked().get("serverbox.kernel").unwrap().repo.as_deref(), Some(r2.as_str()));

        // `prune_repos` removes entries whose repo is no longer allowed.
        let allowed = BTreeSet::new();
        desk.prune_repos(&allowed);
        assert!(desk.store.read_locked().is_empty());
        assert!(!cache.join("serverbox.kernel.fsba").exists());

        // Failed delta write marks cache dirty; next identical refresh reconciles disk cache.
        let blocked_cache = tmp.path().join("blocked-cache");
        std::fs::write(&blocked_cache, b"not-a-dir").unwrap();
        let dirty_desk = DeskCatalog::new(blocked_cache.clone());
        dirty_desk.apply_repo_if(&r1, &Ok(vec![("desk/serverbox.cleanup.fsba".into(), cleanup_bytes.clone())]), &priority, || true);
        assert!(dirty_desk.cache_dirty.load(std::sync::atomic::Ordering::Acquire));
        std::fs::remove_file(&blocked_cache).unwrap();
        dirty_desk.apply_repo_if(&r1, &Ok(vec![("desk/serverbox.cleanup.fsba".into(), cleanup_bytes.clone())]), &priority, || true);
        assert!(!dirty_desk.cache_dirty.load(std::sync::atomic::Ordering::Acquire));
        assert!(blocked_cache.join("serverbox.cleanup.fsba").exists());

        // Failed removal in `write_cache_delta` keeps `cache_dirty` set until retried cleanly.
        let delta_cache = tmp.path().join("delta-remove-fail");
        let delta_desk = DeskCatalog::new(delta_cache.clone());
        delta_desk.apply_repo_if(&r1, &Ok(vec![("desk/serverbox.cleanup.fsba".into(), cleanup_bytes)]), &priority, || true);
        let cleanup_file = delta_cache.join("serverbox.cleanup.fsba");
        std::fs::remove_file(&cleanup_file).unwrap();
        std::fs::create_dir(&cleanup_file).unwrap();
        delta_desk.prune_repos(&BTreeSet::new());
        assert!(delta_desk.cache_dirty.load(std::sync::atomic::Ordering::Acquire));
        // Still blocked in `write_cache` cleanup loop.
        delta_desk.prune_repos(&BTreeSet::new());
        assert!(delta_desk.cache_dirty.load(std::sync::atomic::Ordering::Acquire));
        std::fs::remove_dir(&cleanup_file).unwrap();
        delta_desk.prune_repos(&BTreeSet::new());
        assert!(!delta_desk.cache_dirty.load(std::sync::atomic::Ordering::Acquire));
        assert!(!cleanup_file.exists());
    }

    #[test]
    fn every_shipped_package_is_store_desk_and_reads_signed() {
        let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../store/desk");
        let mut files: Vec<String> = std::fs::read_dir(&dir)
            .unwrap()
            .flatten()
            .filter_map(|e| e.file_name().to_str().and_then(|n| n.strip_suffix(".fsba")).map(str::to_owned))
            .collect();
        files.sort();
        let listed: Vec<&str> = BUNDLED.iter().map(|(id, _)| *id).collect();
        assert_eq!(files, listed, "BUNDLED lists store/desk/");
        for (id, _) in BUNDLED {
            let o = SHIPPED.get(*id).unwrap_or_else(|| panic!("{id} reads"));
            assert_eq!(o.package.signed_by, Some("serverbox-plugin-mldsa87-2026"), "{id} is signed");
        }
    }

    #[test]
    fn null_top_level_host_version_falls_back_to_manifest() {
        let base = url::Url::parse("https://example.com/index.json").unwrap();
        let body = serde_json::json!([
            {
                "id": "acme.future",
                "version": "1.0.0",
                "minHostVersion": null,
                "manifest": {
                    "minHostVersion": { "monitor": "999.0.0" }
                }
            },
            {
                "id": "acme.compat",
                "version": "1.0.0",
                "minHostVersion": null,
                "manifest": {
                    "minHostVersion": { "monitor": "0.1.0" }
                }
            }
        ])
        .to_string();
        let entries = parse_plugin_index(body.as_bytes(), &base).unwrap();
        let ids: Vec<&str> = entries.iter().map(|e| e.id.as_str()).collect();
        assert_eq!(ids, vec!["acme.compat"]);
    }
}
