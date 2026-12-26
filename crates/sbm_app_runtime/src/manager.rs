//! Pluggable plugin registry with atomic generation-based hot reload,
//! explicit permission approval (preventing silent privilege escalation on
//! upgrade/reload), and non-blocking local development directory watching.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime};

use serde::{Deserialize, Serialize};
use serde_json::Value;
use thiserror::Error;
use tokio::sync::{broadcast, watch};
use wasmtime::Engine;

use crate::breaker::{Breaker, Tripped};
use crate::commands::{CommandCall, CommandDef, CommandError, params_of};
use crate::engine::{atomic_write_unique, cache_path_for, remove_cached_component, shared_engine};
use crate::guards::{GUARD_PERMISSION, GuardedAction, Objection, OnFailure, ask_all};
use crate::hooks::{HookEvent, HookKind, HookRate, discovery_backoff, settle_subscription};
use crate::image::{MAX_PLUGIN_ASSET_BYTES, MAX_PLUGIN_ICON_BYTES};
use crate::metrics::MetricStore;
use crate::package::{
    Host, LoadedPackage, MAX_PACKAGE_BYTES, Manifest, PackageError, load_dev_dir, load_fsba, read_bounded,
    read_dev_dir_image_asset, read_file_bounded, read_fsba_image_asset,
};
use crate::probes::{
    ProbeDef, ProbePlan, ProbeResult, ProbeScheduler, RegisteredPluginProbes, validate_probe_defs,
};
use crate::profile::Usage;
use crate::revocation::Revocations;
use crate::settings::SettingDef;
use crate::sign::{replaces, same_publisher_key};
use crate::runtime::{
    AppError, AppHost, ComponentBackend, ExportKind, ExportedMethod, InvokeError, PureSpecHost,
};

static ARCHIVE_NONCE: AtomicU64 = AtomicU64::new(1);

fn write_package_archive(
    dir: &Path,
    id: &str,
    bytes: &[u8],
) -> Result<(PathBuf, bool), std::io::Error> {
    use std::io::Write;

    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    }

    let full_digest = blake3::hash(bytes).to_hex();
    let short = &full_digest[..32];
    let mut candidate = dir.join(format!("{id}-{short}.fsba"));
    loop {
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        match opts.open(&candidate) {
            Ok(mut f) => {
                if let Err(e) = f.write_all(bytes).and_then(|()| f.sync_all()) {
                    let _ = std::fs::remove_file(&candidate);
                    return Err(e);
                }
                return Ok((candidate, true));
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                if let Ok(existing) = read_bounded(&candidate, MAX_PACKAGE_BYTES, true)
                    && blake3::hash(&existing).to_hex() == full_digest
                {
                    return Ok((candidate, false));
                }
                let seq = ARCHIVE_NONCE.fetch_add(1, Ordering::Relaxed);
                candidate = dir.join(format!("{id}-{short}-{seq}.fsba"));
            }
            Err(e) => return Err(e),
        }
    }
}

/// Aborts a spawned helper task when dropped.
pub struct AbortOnDrop(pub Option<tokio::task::JoinHandle<()>>);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        if let Some(h) = self.0.take() {
            h.abort();
        }
    }
}

fn merge_cancel_receivers(
    mut scope_rx: watch::Receiver<bool>,
    caller_cancel: Option<watch::Receiver<bool>>,
) -> (watch::Receiver<bool>, AbortOnDrop) {
    match caller_cancel {
        None => (scope_rx, AbortOnDrop(None)),
        Some(mut ext_rx) => {
            let initially_cancelled = *scope_rx.borrow() || *ext_rx.borrow();
            let (tx, rx) = watch::channel(initially_cancelled);
            let guard = if !initially_cancelled {
                let handle = tokio::spawn(async move {
                    tokio::select! {
                        () = crate::runtime::wait_cancelled(&mut scope_rx) => { let _ = tx.send(true); }
                        () = crate::runtime::wait_cancelled(&mut ext_rx) => { let _ = tx.send(true); }
                    }
                });
                AbortOnDrop(Some(handle))
            } else {
                AbortOnDrop(None)
            };
            (rx, guard)
        }
    }
}

/// Source a plugin was loaded from.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum PluginSource {
    /// Installed `.fsba` stored inside the manager's `packages/` directory.
    Installed { file: PathBuf },
    /// Mounted local development directory watched for live hot reload.
    DevDir { dir: PathBuf },
}

const CACHED_META_SCHEMA_VERSION: u32 = 8;
const CACHED_META_RUNTIME_ABI: &str = concat!(env!("CARGO_PKG_VERSION"), ":wit-app-0.1.0");

/// Cached manifest and export metadata persisted inside `registry.json` so
/// cold startup can list installed plugins immediately without deserializing
/// every `.cwasm` component up front.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct CachedPluginMeta {
    #[serde(default)]
    schema_version: u32,
    #[serde(default)]
    runtime_abi: String,
    manifest: Manifest,
    wasm_digest: String,
    content_digest: String,
    has_web_ui: bool,
    has_native_ui: bool,
    has_server_card: bool,
    has_probes: bool,
    has_hooks: bool,
    methods: Vec<ExportedMethod>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    file_len: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    file_mtime_ns: Option<u128>,
}

fn metadata_fingerprint(meta: &std::fs::Metadata) -> Option<(u64, u128)> {
    let mtime_ns = meta
        .modified()
        .ok()?
        .duration_since(SystemTime::UNIX_EPOCH)
        .ok()?
        .as_nanos();
    Some((meta.len(), mtime_ns))
}

fn file_fingerprint(path: &Path) -> Option<(u64, u128)> {
    let meta = std::fs::metadata(path).ok()?;
    metadata_fingerprint(&meta)
}

/// Reads an installed `.fsba` file and captures its `(len, mtime_ns)` from the
/// same open file descriptor so validation and fingerprinting have no TOCTOU gap.
fn read_fsba_with_fingerprint(path: &Path) -> Result<(LoadedPackage, Option<(u64, u128)>), PackageError> {
    let file = std::fs::File::open(path)?;
    let fp = file.metadata().ok().and_then(|m| metadata_fingerprint(&m));
    let bytes = read_file_bounded(file, MAX_PACKAGE_BYTES)?;
    let pkg = load_fsba(&bytes)?;
    Ok((pkg, fp))
}

/// Tolerates schema evolution or corruption in a single record's `cached_meta`
/// by falling back to `None` (eager restore) instead of discarding `registry.json`.
fn deserialize_cached_meta_lenient<'de, D>(deserializer: D) -> Result<Option<CachedPluginMeta>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let raw = Option::<Value>::deserialize(deserializer)?;
    Ok(raw.and_then(|v| serde_json::from_value::<CachedPluginMeta>(v).ok()))
}

/// Why a plugin is switched.
#[derive(Clone, Copy)]
enum Off {
    /// Someone asked; also for switching on.
    Asked,
    Tripped(Tripped),
    Withdrawn,
}

impl Off {
    fn tripped(self) -> Option<Tripped> {
        match self {
            Self::Tripped(tripped) => Some(tripped),
            Self::Asked | Self::Withdrawn => None,
        }
    }

    fn withdrawn(self) -> bool {
        matches!(self, Self::Withdrawn)
    }

    /// Writes to [rec] that it is [enabled] now, or why it is not.
    fn record(self, rec: &mut RegistryRecord, enabled: bool) {
        rec.enabled = enabled;
        rec.tripped = self.tripped();
        rec.withdrawn = self.withdrawn();
    }
}

/// The version an update replaced, kept so it can be rolled back to.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct PreviousPackage {
    version: String,
    file: PathBuf,
    /// What was approved for that very package.
    approved_permissions: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    signer: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    publisher_key: Option<String>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    content_digest: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    wasm_digest: String,
}

/// Persisted index entry so installed plugins, dev mounts, and approved
/// permissions restore across restarts.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct RegistryRecord {
    id: String,
    source: PluginSource,
    enabled: bool,
    /// Why it was turned off, when it was not a person who did.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    tripped: Option<Tripped>,
    /// Turned off because it was withdrawn: on again once it is replaced.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    withdrawn: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    previous: Option<PreviousPackage>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    rolled_back_from: Option<String>,
    #[serde(default)]
    approved_permissions: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    signer: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    publisher_key: Option<String>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_cached_meta_lenient"
    )]
    cached_meta: Option<CachedPluginMeta>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct RegistryDisk {
    plugins: Vec<RegistryRecord>,
}

/// Preview metadata produced before installing a `.fsba` or mounting a dev dir,
/// allowing the UI to display signer and requested permissions for confirmation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PackagePreview {
    pub id: String,
    pub version: String,
    pub title: String,
    pub description: Option<String>,
    pub glyph: String,
    pub tone: String,
    pub icon: Option<String>,
    pub icon_bytes: Option<Vec<u8>>,
    pub icon_mime: Option<String>,
    pub permissions: Vec<String>,
    /// Allowlisted executables declared for `exec-argv` (`manifest.execAllow`).
    pub exec_allow: Vec<String>,
    /// Allowlisted HTTP targets declared for `network` (`manifest.httpAllow`).
    pub http_allow: Vec<String>,
    /// Target OS families declared by the manifest (empty = all OSes).
    pub os: Vec<String>,
    pub card_slot: Option<String>,
    pub signer: Option<String>,
    /// Fingerprint of the publisher's own key, when it signed the package.
    pub publisher_key: Option<String>,
    pub has_web_ui: bool,
}

/// Public snapshot describing a loaded plugin.
#[derive(Debug, Clone, PartialEq)]
pub struct PluginSnapshot {
    pub id: String,
    pub version: String,
    pub title: String,
    pub description: Option<String>,
    pub glyph: String,
    pub tone: String,
    /// Optional packaged icon path declared by `manifest.icon`.
    pub icon: Option<String>,
    /// Permissions declared by the current manifest.
    pub permissions: Vec<String>,
    /// Allowlisted executables declared for `exec-argv` (`manifest.execAllow`).
    pub exec_allow: Vec<String>,
    /// Allowlisted HTTP targets declared for `network` (`manifest.httpAllow`).
    pub http_allow: Vec<String>,
    /// Target OS families declared by the manifest (empty = all OSes).
    pub os: Vec<String>,
    /// Optional host card slot declared by the manifest (`compute`, `storage`,
    /// `network`, `hardware`, `system`, or `card`).
    pub card_slot: Option<String>,
    /// Subset of [permissions] explicitly approved by the user and granted at runtime.
    pub approved_permissions: Vec<String>,
    /// Newly requested permissions waiting for user approval after an upgrade or reload.
    pub pending_permissions: Vec<String>,
    pub signer: Option<String>,
    /// Fingerprint of the publisher's own key, when it signed the package.
    pub publisher_key: Option<String>,
    pub wasm_digest: String,
    pub generation: u64,
    pub enabled: bool,
    /// Set when it was turned off for failing over and over, until it is turned
    /// on again or replaced.
    pub tripped: Option<Tripped>,
    /// Why ServerBox withdrew this version, when it did: it cannot be turned on.
    pub revoked: Option<String>,
    /// The version [`PluginManager::rollback`] goes back to.
    pub previous_version: Option<String>,
    /// The version it was rolled back from, not to be installed again unasked.
    pub rolled_back_from: Option<String>,
    pub is_dev: bool,
    pub has_native_ui: bool,
    pub has_server_card: bool,
    pub has_probes: bool,
    pub has_hooks: bool,
    pub subscribed_hooks: Vec<HookKind>,
    pub has_web_ui: bool,
    /// Whether it declares settings ([`PluginManager::settings`]).
    pub has_settings: bool,
    /// What it offers to run ([`PluginManager::run_command`]), in one language.
    pub commands: Vec<CommandDef>,
    pub methods: Vec<ExportedMethod>,
    pub source_path: String,
}

/// Lifecycle notification pushed whenever plugins change or hot-reload.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PluginEvent {
    Installed { id: String, generation: u64 },
    Reloaded { id: String, generation: u64 },
    ReloadFailed { id: String, reason: String },
    PermissionsChanged { id: String, pending: Vec<String> },
    /// Turned on or off, withdrawn, or no longer so.
    Toggled { id: String, enabled: bool },
    Removed { id: String },
}

#[derive(Debug, Error)]
pub enum ManagerError {
    #[error(transparent)]
    Package(#[from] PackageError),
    #[error("component compilation failed: {0}")]
    Compile(String),
    #[error("plugin not found: {0}")]
    NotFound(String),
    #[error("plugin is disabled: {0}")]
    Disabled(String),
    #[error("manifest id `{actual}` does not match `{expected}`")]
    IdMismatch { expected: String, actual: String },
    #[error("signed package cannot be replaced by a different publisher")]
    PublisherChanged,
    /// Not signed with the key [publisher]'s installed plugins are.
    #[error("not signed with the key of the other plugins from {publisher}")]
    PublisherKeyChanged { publisher: String },
    /// ServerBox withdrew this version (`revocation`).
    #[error("withdrawn: {reason}")]
    Revoked { reason: String },
    #[error("manifest permissions changed since review; review again before approving")]
    PermissionsChanged,
    #[error("reload superseded by a newer registration for `{0}`")]
    Superseded(String),
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
}

/// On-demand holder for a plugin's compiled [`ComponentBackend`].
///
/// Installed plugins restored from `registry.json` with a fresh
/// [`CachedPluginMeta`] start unloaded so `plugin_init()` and `list()` finish
/// in milliseconds without deserializing every `.cwasm` artifact up front. The
/// first invocation verifies the `.fsba` archive and loads the cached `.cwasm`
/// once, caching the result in `loaded`.
struct LazyBackend {
    loaded: OnceLock<Arc<ComponentBackend>>,
    load_lock: Mutex<()>,
    engine: Engine,
    cache_dir: PathBuf,
    source: PluginSource,
    expected_id: String,
    expected_signer: Option<String>,
    expected_publisher_key: Option<String>,
    expected_wasm_digest: String,
    expected_content_digest: String,
    declared_permissions: Vec<String>,
}

impl LazyBackend {
    #[allow(clippy::too_many_arguments)]
    fn ready(
        backend: Arc<ComponentBackend>,
        engine: Engine,
        cache_dir: PathBuf,
        source: PluginSource,
        expected_id: String,
        expected_signer: Option<String>,
        expected_publisher_key: Option<String>,
        expected_wasm_digest: String,
        expected_content_digest: String,
        declared_permissions: Vec<String>,
    ) -> Self {
        let loaded = OnceLock::new();
        let _ = loaded.set(backend);
        Self {
            loaded,
            load_lock: Mutex::new(()),
            engine,
            cache_dir,
            source,
            expected_id,
            expected_signer,
            expected_publisher_key,
            expected_wasm_digest,
            expected_content_digest,
            declared_permissions,
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn deferred(
        engine: Engine,
        cache_dir: PathBuf,
        source: PluginSource,
        expected_id: String,
        expected_signer: Option<String>,
        expected_publisher_key: Option<String>,
        expected_wasm_digest: String,
        expected_content_digest: String,
        declared_permissions: Vec<String>,
    ) -> Self {
        Self {
            loaded: OnceLock::new(),
            load_lock: Mutex::new(()),
            engine,
            cache_dir,
            source,
            expected_id,
            expected_signer,
            expected_publisher_key,
            expected_wasm_digest,
            expected_content_digest,
            declared_permissions,
        }
    }

    fn get_loaded(&self) -> Option<Arc<ComponentBackend>> {
        self.loaded.get().cloned()
    }

    fn get_or_load(&self, scope_rx: &watch::Receiver<bool>) -> Result<Arc<ComponentBackend>, ManagerError> {
        if *scope_rx.borrow() {
            return Err(ManagerError::Superseded(self.expected_id.clone()));
        }
        if let Some(ready) = self.loaded.get() {
            return Ok(ready.clone());
        }
        let _guard = self.load_lock.lock().unwrap_or_else(|e| e.into_inner());
        if *scope_rx.borrow() {
            return Err(ManagerError::Superseded(self.expected_id.clone()));
        }
        if let Some(ready) = self.loaded.get() {
            return Ok(ready.clone());
        }
        let pkg = match &self.source {
            PluginSource::Installed { file } => {
                let bytes = read_bounded(file, MAX_PACKAGE_BYTES, true)?;
                load_fsba(&bytes)?
            }
            PluginSource::DevDir { dir } => load_dev_dir(dir)?,
        };
        if pkg.manifest.id() != self.expected_id {
            return Err(ManagerError::IdMismatch {
                expected: self.expected_id.clone(),
                actual: pkg.manifest.id(),
            });
        }
        if pkg.signer != self.expected_signer {
            return Err(ManagerError::PublisherChanged);
        }
        // The content digest leaves the signature out.
        if pkg.publisher_key != self.expected_publisher_key {
            return Err(ManagerError::PublisherKeyChanged { publisher: pkg.manifest.publisher.clone() });
        }
        if pkg.content_digest != self.expected_content_digest
            || pkg.wasm_digest != self.expected_wasm_digest
        {
            return Err(ManagerError::Compile(format!(
                "package digest changed on disk for `{}`",
                self.expected_id
            )));
        }
        if !permission_sets_equal(&pkg.manifest.permissions, &self.declared_permissions) {
            return Err(ManagerError::PermissionsChanged);
        }
        if *scope_rx.borrow() {
            return Err(ManagerError::Superseded(self.expected_id.clone()));
        }
        let backend = Arc::new(
            ComponentBackend::load_with_engine(
                self.engine.clone(),
                &pkg.wasm_bytes,
                &pkg.wasm_digest,
                &self.cache_dir,
            )
            .map_err(ManagerError::Compile)?,
        );
        let missing = backend.missing_permissions(&pkg.manifest.permissions);
        if !missing.is_empty() {
            return Err(ManagerError::Compile(format!(
                "component imports require undeclared permissions: {}",
                missing.join(", ")
            )));
        }
        if *scope_rx.borrow() {
            return Err(ManagerError::Superseded(self.expected_id.clone()));
        }
        let _ = self.loaded.set(backend.clone());
        Ok(backend)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct CallIdentity {
    reg_id: u64,
    generation: u64,
    enable_epoch: u64,
}

struct LivePlugin {
    reg_id: u64,
    manifest: Manifest,
    source: PluginSource,
    /// Verified `(file_len, file_mtime_ns)` captured at read/install time so
    /// unrelated `registry.json` writes never re-stat unverified files on disk.
    file_fingerprint: Option<(u64, u128)>,
    signer: Option<String>,
    publisher_key: Option<String>,
    wasm_digest: String,
    content_digest: String,
    has_web_ui: bool,
    has_native_ui: bool,
    has_server_card: bool,
    has_probes: bool,
    has_hooks: bool,
    methods: Vec<ExportedMethod>,
    enabled: bool,
    /// Incremented on every enable/disable toggle so stale outcomes or trips
    /// from a previous enabled lifetime cannot affect a re-enabled plugin.
    enable_epoch: u64,
    breaker: Breaker,
    tripped: Option<Tripped>,
    withdrawn: bool,
    previous: Option<PreviousPackage>,
    rolled_back_from: Option<String>,
    approved_permissions: Vec<String>,
    generation: u64,
    backend: Arc<LazyBackend>,
    /// Validated `probes.spec()` result cached once per plugin generation.
    probe_defs: Option<Vec<ProbeDef>>,
    /// Subscribed `sbm:app/hooks` kinds cached once per plugin generation.
    subscribed_hooks: Option<Vec<HookKind>>,
    /// Next time transient `hooks.subscribed()` discovery may be retried.
    hook_retry_after: Option<Instant>,
    /// Consecutive transient `hooks.subscribed()` discovery failures.
    hook_failures: u32,
    /// Setting this watch channel to `true` cancels in-flight calls belonging
    /// to this generation when hot-reloaded, disabled, or unloaded.
    scope_cancel: watch::Sender<bool>,
}

impl LivePlugin {
    fn call_identity(&self) -> CallIdentity {
        CallIdentity {
            reg_id: self.reg_id,
            generation: self.generation,
            enable_epoch: self.enable_epoch,
        }
    }

    fn cached_meta(&self) -> Option<CachedPluginMeta> {
        if !matches!(self.source, PluginSource::Installed { .. }) {
            return None;
        }
        let (len, mtime) = self.file_fingerprint?;
        Some(CachedPluginMeta {
            schema_version: CACHED_META_SCHEMA_VERSION,
            runtime_abi: CACHED_META_RUNTIME_ABI.to_string(),
            manifest: self.manifest.clone(),
            wasm_digest: self.wasm_digest.clone(),
            content_digest: self.content_digest.clone(),
            has_web_ui: self.has_web_ui,
            has_native_ui: self.has_native_ui,
            has_server_card: self.has_server_card,
            has_probes: self.has_probes,
            has_hooks: self.has_hooks,
            methods: self.methods.clone(),
            file_len: Some(len),
            file_mtime_ns: Some(mtime),
        })
    }

    fn to_record(&self) -> RegistryRecord {
        RegistryRecord {
            id: self.manifest.id(),
            source: self.source.clone(),
            enabled: self.enabled,
            tripped: self.tripped,
            withdrawn: self.withdrawn,
            previous: self.previous.clone(),
            rolled_back_from: self.rolled_back_from.clone(),
            approved_permissions: self.approved_permissions.clone(),
            signer: self.signer.clone(),
            publisher_key: self.publisher_key.clone(),
            cached_meta: self.cached_meta(),
        }
    }

    fn pending_permissions(&self) -> Vec<String> {
        let approved: BTreeSet<&str> = self.approved_permissions.iter().map(String::as_str).collect();
        self.manifest
            .permissions
            .iter()
            .filter(|p| !approved.contains(p.as_str()))
            .cloned()
            .collect()
    }

    fn effective_permissions(&self) -> Vec<String> {
        let declared: BTreeSet<&str> = self.manifest.permissions.iter().map(String::as_str).collect();
        self.approved_permissions
            .iter()
            .filter(|p| declared.contains(p.as_str()))
            .cloned()
            .collect()
    }

    /// What a call of it made now may do.
    fn policy(&self) -> InvocationPolicy {
        InvocationPolicy {
            permissions: self.effective_permissions(),
            exec_allow: self.manifest.exec_allow.clone(),
            http_allow: self.manifest.http_allow.clone(),
            settings: self.manifest.settings.clone(),
        }
    }

    fn snapshot(&self, locale: &str) -> PluginSnapshot {
        let (is_dev, source_path) = match &self.source {
            PluginSource::Installed { file } => (false, file.display().to_string()),
            PluginSource::DevDir { dir } => (true, dir.display().to_string()),
        };
        PluginSnapshot {
            id: self.manifest.id(),
            version: self.manifest.version.clone(),
            title: self.manifest.title_for(locale),
            description: self.manifest.description_for(locale),
            glyph: self.manifest.glyph.clone(),
            tone: self.manifest.tone.clone(),
            icon: self.manifest.icon.clone(),
            permissions: self.manifest.permissions.clone(),
            exec_allow: self.manifest.exec_allow.clone(),
            http_allow: self.manifest.http_allow.clone(),
            os: self.manifest.os.clone(),
            card_slot: self.manifest.card_slot.clone(),
            approved_permissions: self.effective_permissions(),
            pending_permissions: self.pending_permissions(),
            signer: self.signer.clone(),
            publisher_key: self.publisher_key.clone(),
            wasm_digest: self.wasm_digest.clone(),
            generation: self.generation,
            enabled: self.enabled,
            tripped: self.tripped,
            revoked: None,
            previous_version: self.previous.as_ref().map(|p| p.version.clone()),
            rolled_back_from: self.rolled_back_from.clone(),
            is_dev,
            has_native_ui: self.has_native_ui,
            has_server_card: self.has_server_card,
            has_probes: self.has_probes,
            has_hooks: self.has_hooks,
            subscribed_hooks: self.subscribed_hooks.clone().unwrap_or_default(),
            has_web_ui: self.has_web_ui,
            has_settings: !self.manifest.settings.is_empty(),
            commands: self.manifest.commands.iter().map(|c| c.clone().localized(locale)).collect(),
            methods: self.methods.clone(),
            source_path,
        }
    }
}

#[derive(Debug, Clone)]
struct UnresolvedRecord {
    record: RegistryRecord,
    /// True when [record.signer] was verified from the package or persisted
    /// metadata, allowing a same-publisher replacement to inherit prior
    /// `approved_permissions`.
    signer_verified: bool,
}

struct RegistryState {
    plugins: BTreeMap<String, LivePlugin>,
    /// Records from `registry.json` that could not be restored at startup
    /// (e.g. dev dir on an unmounted volume, or an installed `.fsba` whose WIT
    /// interface predates the current host). Preserved across subsequent
    /// registry writes until explicitly removed or replaced.
    unresolved: BTreeMap<String, UnresolvedRecord>,
    next_reg_id: u64,
}

impl RegistryState {
    fn new() -> Self {
        Self {
            plugins: BTreeMap::new(),
            unresolved: BTreeMap::new(),
            next_reg_id: 1,
        }
    }

    fn alloc_reg_id(&mut self) -> u64 {
        let id = self.next_reg_id;
        self.next_reg_id = self.next_reg_id.saturating_add(1);
        id
    }

    fn records(&self) -> Vec<RegistryRecord> {
        let mut by_id: BTreeMap<String, RegistryRecord> = self
            .unresolved
            .iter()
            .map(|(k, u)| (k.clone(), u.record.clone()))
            .collect();
        for (id, p) in &self.plugins {
            by_id.insert(id.clone(), p.to_record());
        }
        by_id.into_values().collect()
    }
}

fn permission_sets_equal(a: &[String], b: &[String]) -> bool {
    let sa: BTreeSet<&str> = a.iter().map(String::as_str).collect();
    let sb: BTreeSet<&str> = b.iter().map(String::as_str).collect();
    sa == sb
}

/// Manages plugin installation, dev-directory mounts, atomic hot reloads, and
/// isolated invocation.
pub struct PluginManager {
    root: PathBuf,
    /// This host, for `minHostVersion`/`maxHostVersion`; unknown in tests that
    /// do not ask.
    host: Option<Host>,
    engine: Engine,
    state: Mutex<RegistryState>,
    /// Serializes state commits and `registry.json` persistence so concurrent
    /// installs/reloads/removals never interleave archive ownership or overwrite
    /// newer registry snapshots.
    commit_lock: Mutex<()>,
    events: broadcast::Sender<PluginEvent>,
    metrics: Arc<MetricStore>,
    probe_scheduler: Mutex<ProbeScheduler>,
    dev_watch_notify: Arc<tokio::sync::Notify>,
    /// Active revocation list and whether it has been persisted to `revoked.json`.
    revocations: Mutex<(Revocations, bool)>,
    hook_rate: Arc<Mutex<HookRate>>,
}

/// Precondition checked atomically under `commit_lock` before replacing an
/// installed plugin. Fails with [`ManagerError::Superseded`] if the plugin was
/// removed or changed in any tracked field.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExpectedInstallState {
    pub reg_id: Option<u64>,
    pub generation: u64,
    pub version: String,
    pub wasm_digest: String,
}

fn check_expected_state(
    st: &RegistryState,
    id: &str,
    expected: Option<&ExpectedInstallState>,
) -> Result<(), ManagerError> {
    let Some(expected) = expected else {
        return Ok(());
    };
    let Some(prev) = st.plugins.get(id) else {
        return Err(ManagerError::Superseded(id.to_string()));
    };
    if expected.reg_id.is_some_and(|reg_id| prev.reg_id != reg_id)
        || prev.generation != expected.generation
        || prev.manifest.version != expected.version
        || !prev.wasm_digest.eq_ignore_ascii_case(&expected.wasm_digest)
    {
        return Err(ManagerError::Superseded(id.to_string()));
    }
    Ok(())
}

/// Runs [work], which waits for a disk, without holding up what else is on the
/// async worker it is called from.
fn off_worker<T>(work: impl FnOnce() -> T) -> T {
    match tokio::runtime::Handle::try_current() {
        Ok(runtime) if runtime.runtime_flavor() == tokio::runtime::RuntimeFlavor::MultiThread => tokio::task::block_in_place(work),
        // The one thread there is, or none of a runtime.
        _ => work(),
    }
}

impl PluginManager {
    pub fn new(root: PathBuf) -> Result<Self, ManagerError> {
        Self::with_engine(root, shared_engine().clone())
    }

    pub fn with_engine(root: PathBuf, engine: Engine) -> Result<Self, ManagerError> {
        Self::with_engine_and_metrics(root, engine, Arc::new(MetricStore::new()))
    }

    pub fn with_engine_and_metrics(
        root: PathBuf,
        engine: Engine,
        metrics: Arc<MetricStore>,
    ) -> Result<Self, ManagerError> {
        std::fs::create_dir_all(root.join("packages"))?;
        std::fs::create_dir_all(root.join("cache"))?;
        let (events, _) = broadcast::channel(64);
        let mgr = Self {
            root,
            host: None,
            engine,
            state: Mutex::new(RegistryState::new()),
            commit_lock: Mutex::new(()),
            events,
            metrics,
            probe_scheduler: Mutex::new(ProbeScheduler::new()),
            dev_watch_notify: Arc::new(tokio::sync::Notify::new()),
            revocations: Mutex::new((Revocations::default(), true)),
            hook_rate: Arc::new(Mutex::new(HookRate::default())),
        };
        match std::fs::read_to_string(mgr.revocations_path()) {
            Ok(raw) => match Revocations::read(&raw) {
                Ok(list) => *mgr.revocations.lock().unwrap_or_else(|e| e.into_inner()) = (list, true),
                Err(e) => eprintln!("[sbm_app_runtime] ignoring invalid revoked.json: {e}"),
            },
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => eprintln!("[sbm_app_runtime] failed to read revoked.json: {e}"),
        }
        mgr.restore_from_disk();
        Ok(mgr)
    }

    /// The host packages have to run on to be installed or updated.
    pub fn with_host(mut self, host: Host) -> Self {
        self.host = Some(host);
        self
    }

    fn revocations_path(&self) -> PathBuf {
        self.root.join("revoked.json")
    }

    /// Takes in the catalog's list of withdrawn packages, if it is newer than the
    /// one in force: turns off what it names. The ids turned off.
    pub fn set_revocations(&self, list: Revocations) -> Result<Vec<String>, ManagerError> {
        // To the end: nothing is installed, replaced or turned on between the list
        // and what it means for the plugins here.
        let _commit_guard = self.commit_lock.lock().unwrap_or_else(|e| e.into_inner());
        type RevocationSummary = (Option<serde_json::Value>, Option<String>, Option<Tripped>);
        let state_summary = || -> BTreeMap<String, RevocationSummary> {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let (ref list, _) = *self.revocations.lock().unwrap_or_else(|e| e.into_inner());
            st.plugins
                .iter()
                .map(|(id, p)| {
                    let reason = matches!(p.source, PluginSource::Installed { .. })
                        .then(|| list.of(&p.manifest, p.publisher_key.as_deref()).map(|e| e.reason.clone()))
                        .flatten();
                    let prev_ver = p.previous.as_ref().map(|o| o.version.clone());
                    (id.clone(), (reason, prev_ver, p.tripped))
                })
                .collect()
        };
        let before = state_summary();
        let (changed, kept) = {
            let mut guard = self.revocations.lock().unwrap_or_else(|e| e.into_inner());
            let (ref mut current, ref mut persisted) = *guard;
            if current.is_older_than(&list) {
                let kept = list.raw().map_or(Ok(()), |raw| atomic_write_unique(&self.revocations_path(), raw.as_bytes()));
                // In force now, also where it could not be kept.
                *current = list;
                *persisted = kept.is_ok();
                (true, kept)
            } else if !*persisted && current.is_same_as(&list) {
                let kept = list.raw().map_or(Ok(()), |raw| atomic_write_unique(&self.revocations_path(), raw.as_bytes()));
                *persisted = kept.is_ok();
                (false, kept)
            } else {
                return Ok(Vec::new());
            }
        };
        if !changed {
            kept?;
            return Ok(Vec::new());
        }
        let off = self.hold_to_revocations()?;
        for id in &off {
            eprintln!("[sbm_app_runtime] {id} turned off: withdrawn");
        }
        // One that was off already, dropped a revoked previous archive, or
        // changed its revocation state reads otherwise.
        for (id, summary) in state_summary() {
            if off.contains(&id) || before.get(&id) == Some(&summary) {
                continue;
            }
            let enabled = self.state.lock().unwrap_or_else(|e| e.into_inner()).plugins.get(&id).is_some_and(|p| p.enabled);
            let _ = self.events.send(PluginEvent::Toggled { id, enabled });
        }
        kept?;
        Ok(off)
    }

    /// Turns off the plugins the list in force names, and drops the versions it
    /// names of those kept to go back to. The ids turned off. For a caller that
    /// holds `commit_lock`, or that nobody else can be beside.
    fn hold_to_revocations(&self) -> Result<Vec<String>, ManagerError> {
        let (records, off, tripped_withdrawn, stale) = {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let rev_guard = self.revocations.lock().unwrap_or_else(|e| e.into_inner());
            let list = &rev_guard.0;
            let mut stale = Vec::new();
            let mut off = Vec::new();
            let mut tripped_withdrawn = Vec::new();
            for (id, p) in st.plugins.iter_mut() {
                // Signed as the version in use, or it was not kept.
                stale.extend(
                    p.previous
                        .take_if(|old| list.find(id, &old.version, p.publisher_key.as_deref()).is_some()),
                );
                let is_revoked = matches!(p.source, PluginSource::Installed { .. })
                    && list.of(&p.manifest, p.publisher_key.as_deref()).is_some();
                if is_revoked {
                    if p.enabled {
                        off.push(id.clone());
                    } else if p.tripped.is_some() {
                        tripped_withdrawn.push(id.clone());
                    }
                }
            }
            drop(rev_guard);
            if off.is_empty() && tripped_withdrawn.is_empty() && stale.is_empty() {
                return Ok(off);
            }
            let mut records = st.records();
            for rec in records
                .iter_mut()
                .filter(|rec| off.contains(&rec.id) || tripped_withdrawn.contains(&rec.id))
            {
                Off::Withdrawn.record(rec, false);
            }
            (records, off, tripped_withdrawn, stale)
        };
        let written = self.write_registry_records(records);
        // Off now, whether or not that could be written down.
        for id in &off {
            self.apply_switch(id, false, Off::Withdrawn);
        }
        if !tripped_withdrawn.is_empty() {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            for id in &tripped_withdrawn {
                if let Some(entry) = st.plugins.get_mut(id) {
                    entry.tripped = None;
                    entry.withdrawn = true;
                    entry.enable_epoch = entry.enable_epoch.wrapping_add(1);
                }
            }
        }
        written?;
        for old in stale {
            let _ = std::fs::remove_file(old.file);
        }
        Ok(off)
    }

    /// Why [plugin] was withdrawn, when it was. One being developed never is.
    fn revoked(&self, plugin: &LivePlugin, locale: &str) -> Option<String> {
        if matches!(plugin.source, PluginSource::DevDir { .. }) {
            return None;
        }
        self.revoked_reason(&plugin.manifest, plugin.publisher_key.as_deref(), locale)
    }

    fn revoked_reason(&self, manifest: &Manifest, publisher_key: Option<&str>, locale: &str) -> Option<String> {
        let guard = self.revocations.lock().unwrap_or_else(|e| e.into_inner());
        guard.0.of(manifest, publisher_key).map(|entry| entry.reason_for(locale))
    }

    /// [plugin] as the clients see it.
    fn snapshot_of(&self, plugin: &LivePlugin, locale: &str) -> PluginSnapshot {
        PluginSnapshot { revoked: self.revoked(plugin, locale), ..plugin.snapshot(locale) }
    }

    fn check_host(host: Option<Host>, pkg: &LoadedPackage) -> Result<(), PackageError> {
        host.map_or(Ok(()), |host| pkg.manifest.check_host_version(host))
    }

    /// Returns the shared host [`MetricStore`] backing `sbm:app/metrics`.
    pub fn metrics(&self) -> Arc<MetricStore> {
        self.metrics.clone()
    }

    pub fn subscribe(&self) -> broadcast::Receiver<PluginEvent> {
        self.events.subscribe()
    }

    fn cache_dir(&self) -> PathBuf {
        self.root.join("cache")
    }

    fn packages_dir(&self) -> PathBuf {
        self.root.join("packages")
    }

    fn registry_path(&self) -> PathBuf {
        self.root.join("registry.json")
    }

    fn write_registry_records(&self, records: Vec<RegistryRecord>) -> Result<(), ManagerError> {
        let bytes = serde_json::to_vec_pretty(&RegistryDisk { plugins: records })
            .map_err(|e| ManagerError::Io(std::io::Error::other(e)))?;
        atomic_write_unique(&self.registry_path(), &bytes)?;
        Ok(())
    }

    /// `file` of a record, where `packages/` is now. A record names its whole
    /// path, and iOS gives an app another container with every update.
    fn relocate(&self, file: &mut PathBuf) {
        if let Some(name) = file.file_name() {
            let here = self.packages_dir().join(name);
            if here.is_file() {
                *file = here;
            }
        }
    }

    fn restore_from_disk(&self) {
        let Ok(raw) = std::fs::read(self.registry_path()) else { return };
        let disk = match serde_json::from_slice::<RegistryDisk>(&raw) {
            Ok(disk) => disk,
            Err(err) => {
                eprintln!("[sbm_app_runtime] corrupt registry.json; moving aside before reset: {err}");
                let _ = std::fs::rename(
                    self.registry_path(),
                    self.root.join("registry.json.corrupt"),
                );
                return;
            }
        };

        let mut eager_records = Vec::new();
        let cache_dir = self.cache_dir();

        for mut rec in disk.plugins {
            if let PluginSource::Installed { file } = &mut rec.source {
                self.relocate(file);
            }
            if let Some(previous) = &mut rec.previous {
                self.relocate(&mut previous.file);
            }
            if let PluginSource::Installed { ref file } = rec.source
                && let Some(meta) = rec.cached_meta.as_ref()
                && meta.schema_version == CACHED_META_SCHEMA_VERSION
                && meta.runtime_abi == CACHED_META_RUNTIME_ABI
                && meta.manifest.id() == rec.id
                && rec.signer.as_deref().is_none_or(crate::sign::is_first_party_key)
                && meta.manifest.validate(rec.signer.as_deref()).is_ok()
                && let (Some(expected_len), Some(expected_mtime)) = (meta.file_len, meta.file_mtime_ns)
                && file_fingerprint(file) == Some((expected_len, expected_mtime))
            {
                let lazy = Arc::new(LazyBackend::deferred(
                    self.engine.clone(),
                    cache_dir.clone(),
                    rec.source.clone(),
                    rec.id.clone(),
                    rec.signer.clone(),
                    rec.publisher_key.clone(),
                    meta.wasm_digest.clone(),
                    meta.content_digest.clone(),
                    meta.manifest.permissions.clone(),
                ));
                let (tx, _) = watch::channel(false);
                let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                let reg_id = st.alloc_reg_id();
                st.unresolved.remove(&rec.id);
                st.plugins.insert(
                    rec.id,
                    LivePlugin {
                        reg_id,
                        manifest: meta.manifest.clone(),
                        source: rec.source,
                        file_fingerprint: Some((expected_len, expected_mtime)),
                        signer: rec.signer,
                        publisher_key: rec.publisher_key,
                        wasm_digest: meta.wasm_digest.clone(),
                        content_digest: meta.content_digest.clone(),
                        has_web_ui: meta.has_web_ui,
                        has_native_ui: meta.has_native_ui,
                        has_server_card: meta.has_server_card,
                        has_probes: meta.has_probes,
                        has_hooks: meta.has_hooks,
                        methods: meta.methods.clone(),
                        enabled: rec.enabled,
                        enable_epoch: 1,
                        breaker: Breaker::default(),
                        tripped: rec.tripped,
                        withdrawn: rec.withdrawn,
                        previous: rec.previous,
                        rolled_back_from: rec.rolled_back_from,
                        approved_permissions: rec.approved_permissions,
                        generation: 1,
                        backend: lazy,
                        probe_defs: None,
                        subscribed_hooks: None,
                        hook_retry_after: None,
                        hook_failures: 0,
                        scope_cancel: tx,
                    },
                );
                continue;
            }
            eager_records.push(rec);
        }

        enum RestoreOutcome {
            Live {
                rec: Box<RegistryRecord>,
                pkg: Box<LoadedPackage>,
                file_fp: Option<(u64, u128)>,
                backend: Arc<ComponentBackend>,
            },
            Unresolved {
                rec: Box<RegistryRecord>,
                signer_verified: bool,
            },
        }

        let mut persist_upgraded_registry = false;
        if !eager_records.is_empty() {
            let worker_count = std::thread::available_parallelism()
                .map(|n| n.get())
                .unwrap_or(2)
                .clamp(1, 4)
                .min(eager_records.len());
            let queue = Mutex::new(eager_records.into_iter());
            let outcomes = Mutex::new(Vec::new());

            std::thread::scope(|scope| {
                for _ in 0..worker_count {
                    scope.spawn(|| {
                        loop {
                            let next = queue
                                .lock()
                                .unwrap_or_else(|e| e.into_inner())
                                .next();
                            let Some(mut rec) = next else { break };
                            let loaded = match &rec.source {
                                PluginSource::Installed { file } => {
                                    read_fsba_with_fingerprint(file)
                                }
                                PluginSource::DevDir { dir } => {
                                    load_dev_dir(dir).map(|pkg| (pkg, None))
                                }
                            };
                            let outcome = match loaded {
                                Err(_) => RestoreOutcome::Unresolved {
                                    signer_verified: rec
                                        .signer
                                        .as_deref()
                                        .is_some_and(crate::sign::is_installed_first_party_key),
                                    rec: Box::new(rec),
                                },
                                Ok((mut pkg, file_fp)) => {
                                    if pkg.manifest.id() != rec.id
                                        || !same_publisher_key(rec.publisher_key.as_deref(), pkg.publisher_key.as_deref())
                                    {
                                        RestoreOutcome::Unresolved {
                                            rec: Box::new(rec),
                                            signer_verified: false,
                                        }
                                    } else if let Some(expected) = rec.signer.as_deref()
                                        && pkg.signer.as_deref() != Some(expected)
                                    {
                                        RestoreOutcome::Unresolved {
                                            rec: Box::new(rec),
                                            signer_verified: false,
                                        }
                                    } else {
                                        if rec.signer.is_none() {
                                            rec.signer = pkg.signer.clone();
                                        }
                                        rec.publisher_key = pkg.publisher_key.clone();
                                        match ComponentBackend::load_with_engine(
                                            self.engine.clone(),
                                            &pkg.wasm_bytes,
                                            &pkg.wasm_digest,
                                            &cache_dir,
                                        ) {
                                            Ok(backend)
                                                if backend
                                                    .missing_permissions(&pkg.manifest.permissions)
                                                    .is_empty() =>
                                            {
                                                // Drop raw Wasm bytes immediately so parallel workers do
                                                // not retain every decoded archive in memory until merge.
                                                pkg.wasm_bytes = Vec::new();
                                                RestoreOutcome::Live {
                                                    rec: Box::new(rec),
                                                    pkg: Box::new(pkg),
                                                    file_fp,
                                                    backend: Arc::new(backend),
                                                }
                                            }
                                            _ => RestoreOutcome::Unresolved {
                                                rec: Box::new(rec),
                                                signer_verified: true,
                                            },
                                        }
                                    }
                                }
                            };
                            outcomes
                                .lock()
                                .unwrap_or_else(|e| e.into_inner())
                                .push(outcome);
                        }
                    });
                }
            });

            let outcomes = outcomes.into_inner().unwrap_or_else(|e| e.into_inner());
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            for outcome in outcomes {
                match outcome {
                    RestoreOutcome::Unresolved {
                        rec,
                        signer_verified,
                    } => {
                        let rec = *rec;
                        st.unresolved.insert(
                            rec.id.clone(),
                            UnresolvedRecord {
                                record: rec,
                                signer_verified,
                            },
                        );
                    }
                    RestoreOutcome::Live {
                        rec,
                        pkg,
                        file_fp,
                        backend,
                    } => {
                        let rec = *rec;
                        let pkg = *pkg;
                        if matches!(rec.source, PluginSource::Installed { .. }) {
                            persist_upgraded_registry = true;
                        }
                        let has_native_ui = backend.has_native_ui();
                        let has_server_card = backend.has_server_card();
                        let has_probes = backend.has_probes();
                        let has_hooks = backend.has_hooks();
                        let methods = backend.exported_methods();
                        let lazy = Arc::new(LazyBackend::ready(
                            backend,
                            self.engine.clone(),
                            cache_dir.clone(),
                            rec.source.clone(),
                            rec.id.clone(),
                            pkg.signer.clone(),
                            pkg.publisher_key.clone(),
                            pkg.wasm_digest.clone(),
                            pkg.content_digest.clone(),
                            pkg.manifest.permissions.clone(),
                        ));
                        let (tx, _) = watch::channel(false);
                        let reg_id = st.alloc_reg_id();
                        st.unresolved.remove(&rec.id);
                        st.plugins.insert(
                            rec.id,
                            LivePlugin {
                                reg_id,
                                manifest: pkg.manifest,
                                source: rec.source,
                                file_fingerprint: file_fp,
                                signer: pkg.signer,
                                publisher_key: pkg.publisher_key,
                                wasm_digest: pkg.wasm_digest,
                                content_digest: pkg.content_digest,
                                has_web_ui: pkg.has_web_ui,
                                has_native_ui,
                                has_server_card,
                                has_probes,
                                has_hooks,
                                methods,
                                enabled: rec.enabled,
                                enable_epoch: 1,
                                breaker: Breaker::default(),
                                tripped: rec.tripped,
                                withdrawn: rec.withdrawn,
                                previous: rec.previous,
                                rolled_back_from: rec.rolled_back_from,
                                approved_permissions: rec.approved_permissions,
                                generation: 1,
                                backend: lazy,
                                probe_defs: None,
                                subscribed_hooks: None,
                                hook_retry_after: None,
                                hook_failures: 0,
                                scope_cancel: tx,
                            },
                        );
                    }
                }
            }
        }

        if persist_upgraded_registry {
            let records = self
                .state
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .records();
            let _ = self.write_registry_records(records);
        }
        // The list may have been kept and the registry not, or be an older one
        // put back.
        if let Err(e) = self.hold_to_revocations() {
            eprintln!("[sbm_app_runtime] writing down withdrawn plugins failed: {e}");
        }

        self.prune_orphan_cache_files();
    }

    /// Removes `.cwasm` artifacts in `cache/` that no installed or unresolved
    /// plugin record references, or that another engine backend compiled.
    fn prune_orphan_cache_files(&self) {
        let cache = self.cache_dir();
        let active: BTreeSet<PathBuf> = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let mut set: BTreeSet<PathBuf> = st
                .plugins
                .values()
                .map(|p| cache_path_for(&self.engine, &p.wasm_digest, &cache))
                .collect();
            for u in st.unresolved.values() {
                if let Some(meta) = u.record.cached_meta.as_ref() {
                    set.insert(cache_path_for(&self.engine, &meta.wasm_digest, &cache));
                }
            }
            set
        };
        let Ok(entries) = std::fs::read_dir(&cache) else { return };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("cwasm") {
                continue;
            }
            if !active.contains(&path) {
                let _ = std::fs::remove_file(&path);
            }
        }
    }

    async fn resolve_backend(
        lazy: Arc<LazyBackend>,
        scope_rx: watch::Receiver<bool>,
    ) -> Result<Arc<ComponentBackend>, ManagerError> {
        if *scope_rx.borrow() {
            return Err(ManagerError::Superseded(lazy.expected_id.clone()));
        }
        if let Some(ready) = lazy.get_loaded() {
            return Ok(ready);
        }
        tokio::task::spawn_blocking(move || lazy.get_or_load(&scope_rx))
            .await
            .map_err(|e| ManagerError::Io(std::io::Error::other(e)))?
    }

    /// Resolves [lazy] while racing against [cancel_rx] so a cancelled caller
    /// returns [`AppError::Cancelled`] immediately without interrupting a shared
    /// in-progress backend load for other callers.
    async fn resolve_backend_cancellable(
        lazy: Arc<LazyBackend>,
        scope_rx: watch::Receiver<bool>,
        mut cancel_rx: watch::Receiver<bool>,
    ) -> Result<Arc<ComponentBackend>, InvokeFailure> {
        if *cancel_rx.borrow() {
            return Err(InvokeFailure::Invoke(InvokeError::App(AppError::Cancelled)));
        }
        if let Some(ready) = lazy.get_loaded() {
            return Ok(ready);
        }
        let load = Self::resolve_backend(lazy, scope_rx);
        tokio::pin!(load);
        tokio::select! {
            biased;
            () = crate::runtime::wait_cancelled(&mut cancel_rx) => {
                Err(InvokeFailure::Invoke(InvokeError::App(AppError::Cancelled)))
            }
            res = &mut load => match res {
                Ok(backend) => Ok(backend),
                Err(ManagerError::Superseded(_)) => {
                    Err(InvokeFailure::Invoke(InvokeError::App(AppError::Cancelled)))
                }
                Err(e) => Err(InvokeFailure::Manager(e)),
            }
        }
    }

    /// Inspects a `.fsba` archive without installing or compiling it.
    /// A package [host] cannot run is refused here, before anyone is asked to
    /// approve it.
    pub fn inspect_fsba(bytes: &[u8], locale: &str, host: Option<Host>) -> Result<PackagePreview, ManagerError> {
        let pkg = load_fsba(bytes)?;
        Self::check_host(host, &pkg)?;
        Ok(preview_of(&pkg, locale))
    }

    /// Inspects a local development directory without mounting or compiling it.
    pub fn inspect_dev_dir(dir: &Path, locale: &str, host: Option<Host>) -> Result<PackagePreview, ManagerError> {
        let pkg = load_dev_dir(dir)?;
        Self::check_host(host, &pkg)?;
        Ok(preview_of(&pkg, locale))
    }

    /// Refuses a [pkg] another publisher made: one that replaces a signed
    /// package without its signature, or that is not signed with the key the
    /// publisher's installed plugins are (trusted on first use, and for as long
    /// as one of them is installed). A development directory, never signed, is
    /// held only to the plugin it replaces.
    fn check_publisher_replacement(st: &RegistryState, pkg: &LoadedPackage, dev: bool) -> Result<(), ManagerError> {
        let id = &pkg.manifest.id();
        let prev_signer = st
            .plugins
            .get(id)
            .and_then(|p| p.signer.as_deref())
            .or_else(|| st.unresolved.get(id).and_then(|u| u.record.signer.as_deref()));
        if !replaces(prev_signer, pkg.signer.as_deref()) {
            return Err(ManagerError::PublisherChanged);
        }
        let publisher = &pkg.manifest.publisher;
        let of_publisher = |other: &str| match dev {
            true => other == id,
            false => other.split_once('.').is_some_and(|(p, _)| p == publisher),
        };
        let mut known = st
            .plugins
            .iter()
            .map(|(id, p)| (id, &p.publisher_key))
            .chain(st.unresolved.iter().map(|(id, u)| (id, &u.record.publisher_key)))
            .filter(|(id, _)| of_publisher(id));
        if !known.all(|(_, key)| same_publisher_key(key.as_deref(), pkg.publisher_key.as_deref())) {
            return Err(ManagerError::PublisherKeyChanged { publisher: publisher.clone() });
        }
        Ok(())
    }

    /// Whether [backend] is what [manifest] says: it asks for the permissions
    /// it imports, and answers for what it declares.
    fn check_backend(backend: &ComponentBackend, manifest: &Manifest) -> Result<(), ManagerError> {
        manifest
            .check_exports(backend)
            .map_err(|why| ManagerError::Package(PackageError::InvalidManifest(why)))?;
        let missing = backend.missing_permissions(&manifest.permissions);
        if !missing.is_empty() {
            return Err(ManagerError::Package(PackageError::InvalidManifest(format!(
                "missing permissions required by component imports: {}",
                missing.join(", ")
            ))));
        }
        Ok(())
    }

    /// Reads and validates a packaged image asset (`asset://...` or
    /// `manifest.icon`) from an installed `.fsba` archive or mounted dev dir.
    pub fn read_asset(&self, id: &str, rel_path: &str) -> Result<(Vec<u8>, String), ManagerError> {
        let (source, expected_signer, expected_key, is_manifest_icon) = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let p = st
                .plugins
                .get(id)
                .ok_or_else(|| ManagerError::NotFound(id.to_string()))?;
            let is_icon = p
                .manifest
                .icon
                .as_deref()
                .is_some_and(|icon| icon.strip_prefix("./").unwrap_or(icon) == rel_path.strip_prefix("./").unwrap_or(rel_path));
            (p.source.clone(), p.signer.clone(), p.publisher_key.clone(), is_icon)
        };
        let cap = if is_manifest_icon {
            MAX_PLUGIN_ICON_BYTES
        } else {
            MAX_PLUGIN_ASSET_BYTES
        };
        match source {
            PluginSource::Installed { file } => {
                let archive = read_bounded(&file, MAX_PACKAGE_BYTES, true)?;
                Ok(read_fsba_image_asset(
                    &archive,
                    rel_path,
                    expected_signer.as_deref(),
                    expected_key.as_deref(),
                    cap,
                )?)
            }
            PluginSource::DevDir { dir } => Ok(read_dev_dir_image_asset(&dir, rel_path, cap)?),
        }
    }

    /// Installs or atomically upgrades a plugin from `.fsba` bytes.
    ///
    /// Pass [approve_permissions] = `true` only after the user explicitly
    /// reviewed and confirmed the requested permissions. When
    /// [reviewed_permissions] is supplied alongside `approve_permissions = true`,
    /// installation fails with [`ManagerError::PermissionsChanged`] if the
    /// package manifest does not match what the user reviewed.
    pub fn install_fsba(
        &self,
        bytes: &[u8],
        locale: &str,
        approve_permissions: bool,
    ) -> Result<PluginSnapshot, ManagerError> {
        self.install_fsba_checked(bytes, locale, approve_permissions, None)
    }

    pub fn install_fsba_checked(
        &self,
        bytes: &[u8],
        locale: &str,
        approve_permissions: bool,
        reviewed_permissions: Option<&[String]>,
    ) -> Result<PluginSnapshot, ManagerError> {
        self.install_fsba_with_grants(
            bytes,
            locale,
            approve_permissions,
            reviewed_permissions,
            None,
            None,
            None,
            None,
            None,
        )
    }

    /// Installs a `.fsba` package with optional [pre_approved_permissions] and
    /// [initial_enabled] honored only on genuinely fresh installs (no live or
    /// unresolved record for the same plugin ID); grants are intersected with
    /// the declared manifest permissions. When [expected_state] is provided,
    /// the install succeeds only if the live plugin still matches it at commit.
    #[allow(clippy::too_many_arguments)]
    pub fn install_fsba_with_grants(
        &self,
        bytes: &[u8],
        locale: &str,
        approve_permissions: bool,
        reviewed_permissions: Option<&[String]>,
        reviewed_exec_allow: Option<&[String]>,
        reviewed_http_allow: Option<&[String]>,
        pre_approved_permissions: Option<&[String]>,
        initial_enabled: Option<bool>,
        expected_state: Option<&ExpectedInstallState>,
    ) -> Result<PluginSnapshot, ManagerError> {
        let pkg = load_fsba(bytes)?;
        Self::check_host(self.host, &pkg)?;
        if approve_permissions {
            if let Some(reviewed) = reviewed_permissions
                && !permission_sets_equal(&pkg.manifest.permissions, reviewed)
            {
                return Err(ManagerError::PermissionsChanged);
            }
            if let Some(reviewed_allow) = reviewed_exec_allow
                && !permission_sets_equal(&pkg.manifest.exec_allow, reviewed_allow)
            {
                return Err(ManagerError::PermissionsChanged);
            }
            if let Some(reviewed_http) = reviewed_http_allow
                && !permission_sets_equal(&pkg.manifest.http_allow, reviewed_http)
            {
                return Err(ManagerError::PermissionsChanged);
            }
        }
        self.install_loaded(
            pkg,
            bytes,
            locale,
            approve_permissions,
            pre_approved_permissions,
            initial_enabled,
            expected_state,
            None,
        )
    }

    /// Puts back the version the last update replaced, with the permissions
    /// approved for it then; the version it replaces can be gone back to the
    /// same way. [`ManagerError::NotFound`] when there is none.
    pub fn rollback(&self, id: &str, locale: &str) -> Result<PluginSnapshot, ManagerError> {
        self.rollback_version(id, None, locale)
    }

    /// Like [`Self::rollback`], failing with [`ManagerError::Superseded`] when
    /// [expected_version] is provided and no longer matches the retained version.
    pub fn rollback_version(
        &self,
        id: &str,
        expected_version: Option<&str>,
        locale: &str,
    ) -> Result<PluginSnapshot, ManagerError> {
        let not_found = || ManagerError::NotFound(id.to_string());
        let (previous, expected) = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let entry = st.plugins.get(id).ok_or_else(not_found)?;
            let previous = entry.previous.clone().ok_or_else(not_found)?;
            if expected_version.is_some_and(|want| previous.version != want) {
                return Err(ManagerError::Superseded(id.to_string()));
            }
            let expected = ExpectedInstallState {
                reg_id: Some(entry.reg_id),
                generation: entry.generation,
                version: entry.manifest.version.clone(),
                wasm_digest: entry.wasm_digest.clone(),
            };
            (previous, expected)
        };
        let bytes = read_bounded(&previous.file, MAX_PACKAGE_BYTES, true)?;
        let pkg = load_fsba(&bytes)?;
        if pkg.manifest.id() != id {
            return Err(ManagerError::IdMismatch { expected: id.to_string(), actual: pkg.manifest.id() });
        }
        if pkg.signer != previous.signer {
            return Err(ManagerError::PublisherChanged);
        }
        if pkg.publisher_key != previous.publisher_key {
            return Err(ManagerError::PublisherKeyChanged { publisher: pkg.manifest.publisher.clone() });
        }
        if pkg.manifest.version != previous.version
            || previous.content_digest.is_empty()
            || previous.wasm_digest.is_empty()
            || pkg.content_digest != previous.content_digest
            || pkg.wasm_digest != previous.wasm_digest
        {
            return Err(ManagerError::Compile(format!(
                "rollback archive digest changed on disk for `{id}`"
            )));
        }
        Self::check_host(self.host, &pkg)?;
        let approved = &previous.approved_permissions;
        self.install_loaded(pkg, &bytes, locale, false, None, None, Some(&expected), Some(approved))
    }

    /// Installs a checked [pkg] of [bytes]. [rollback] is what was approved for
    /// it before, when it is put back rather than installed.
    #[allow(clippy::too_many_arguments)]
    fn install_loaded(
        &self,
        pkg: LoadedPackage,
        bytes: &[u8],
        locale: &str,
        approve_permissions: bool,
        pre_approved_permissions: Option<&[String]>,
        initial_enabled: Option<bool>,
        expected_state: Option<&ExpectedInstallState>,
        rollback: Option<&[String]>,
    ) -> Result<PluginSnapshot, ManagerError> {
        if let Some(reason) = self.revoked_reason(&pkg.manifest, pkg.publisher_key.as_deref(), locale) {
            return Err(ManagerError::Revoked { reason });
        }
        let id = pkg.manifest.id();
        // Fast pre-check before compiling Wasm.
        {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            check_expected_state(&st, &id, expected_state)?;
            Self::check_publisher_replacement(&st, &pkg, false)?;
        }
        let backend = ComponentBackend::load_with_engine(
            self.engine.clone(),
            &pkg.wasm_bytes,
            &pkg.wasm_digest,
            &self.cache_dir(),
        )
        .map_err(ManagerError::Compile)?;
        Self::check_backend(&backend, &pkg.manifest)?;

        // Serialize archive creation, commit, and rollback under `commit_lock`
        // so concurrent installs or removals can never race on a shared
        // content-addressed `.fsba` path.
        let _commit_guard = self.commit_lock.lock().unwrap_or_else(|e| e.into_inner());
        // Asked again where no list can come into force under the answer.
        if let Some(reason) = self.revoked_reason(&pkg.manifest, pkg.publisher_key.as_deref(), locale) {
            return Err(ManagerError::Revoked { reason });
        }
        let (pkg_path, created_pkg) = write_package_archive(&self.packages_dir(), &id, bytes)?;
        let file_fp = file_fingerprint(&pkg_path);

        match self.commit_install_locked(
            pkg,
            PluginSource::Installed { file: pkg_path.clone() },
            file_fp,
            Arc::new(backend),
            locale,
            approve_permissions,
            pre_approved_permissions,
            initial_enabled,
            expected_state,
            rollback,
        ) {
            Ok((snapshot, was_existing)) => {
                drop(_commit_guard);
                self.emit_post_commit(&snapshot, was_existing);
                Ok(snapshot)
            }
            Err(e) => {
                if created_pkg {
                    let _ = std::fs::remove_file(&pkg_path);
                }
                Err(e)
            }
        }
    }

    /// Mounts a local development directory containing `manifest.json` + `backend.wasm`.
    pub fn mount_dev_dir(
        &self,
        dir: PathBuf,
        locale: &str,
        approve_permissions: bool,
    ) -> Result<PluginSnapshot, ManagerError> {
        self.mount_dev_dir_checked(dir, locale, approve_permissions, None, None, None)
    }

    pub fn mount_dev_dir_checked(
        &self,
        dir: PathBuf,
        locale: &str,
        approve_permissions: bool,
        reviewed_permissions: Option<&[String]>,
        reviewed_exec_allow: Option<&[String]>,
        reviewed_http_allow: Option<&[String]>,
    ) -> Result<PluginSnapshot, ManagerError> {
        let pkg = load_dev_dir(&dir)?;
        Self::check_host(self.host, &pkg)?;
        if approve_permissions {
            if let Some(reviewed) = reviewed_permissions
                && !permission_sets_equal(&pkg.manifest.permissions, reviewed)
            {
                return Err(ManagerError::PermissionsChanged);
            }
            if let Some(reviewed_allow) = reviewed_exec_allow
                && !permission_sets_equal(&pkg.manifest.exec_allow, reviewed_allow)
            {
                return Err(ManagerError::PermissionsChanged);
            }
            if let Some(reviewed_http) = reviewed_http_allow
                && !permission_sets_equal(&pkg.manifest.http_allow, reviewed_http)
            {
                return Err(ManagerError::PermissionsChanged);
            }
        }
        // Fast pre-check before compiling Wasm: unsigned dev dir cannot replace
        // a signed first-party plugin and inherit its approved permissions.
        {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            Self::check_publisher_replacement(&st, &pkg, true)?;
        }
        let backend = ComponentBackend::load_with_engine(
            self.engine.clone(),
            &pkg.wasm_bytes,
            &pkg.wasm_digest,
            &self.cache_dir(),
        )
        .map_err(ManagerError::Compile)?;
        Self::check_backend(&backend, &pkg.manifest)?;

        let (snapshot, was_existing) = self.commit_install(
            pkg,
            PluginSource::DevDir { dir },
            None,
            Arc::new(backend),
            locale,
            approve_permissions,
            None,
            None,
        )?;
        self.emit_post_commit(&snapshot, was_existing);
        self.dev_watch_notify.notify_one();
        Ok(snapshot)
    }

    /// Atomically reloads [id] from its backing source. If compilation,
    /// validation, id verification, or registration identity check fails, the
    /// previous generation remains active untouched. Newly declared permissions
    /// are never granted silently.
    pub fn reload(&self, id: &str, locale: &str) -> Result<PluginSnapshot, ManagerError> {
        let (source, expected_reg_id) = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            st.plugins
                .get(id)
                .map(|p| (p.source.clone(), p.reg_id))
                .ok_or_else(|| ManagerError::NotFound(id.to_string()))?
        };
        let loaded = match &source {
            PluginSource::Installed { file } => read_fsba_with_fingerprint(file),
            PluginSource::DevDir { dir } => load_dev_dir(dir)
                .and_then(|pkg| Self::check_host(self.host, &pkg).map(|()| (pkg, None))),
        };
        let (pkg, file_fp) = match loaded {
            Ok(pair) => pair,
            Err(e) => {
                let _ = self.events.send(PluginEvent::ReloadFailed {
                    id: id.to_string(),
                    reason: e.to_string(),
                });
                return Err(e.into());
            }
        };
        let actual_id = pkg.manifest.id();
        if actual_id != id {
            let err = ManagerError::IdMismatch {
                expected: id.to_string(),
                actual: actual_id,
            };
            let _ = self.events.send(PluginEvent::ReloadFailed {
                id: id.to_string(),
                reason: err.to_string(),
            });
            return Err(err);
        }

        if matches!(source, PluginSource::Installed { .. })
            && let Some(reason) = self.revoked_reason(&pkg.manifest, pkg.publisher_key.as_deref(), locale)
        {
            let err = ManagerError::Revoked { reason };
            let _ = self.events.send(PluginEvent::ReloadFailed {
                id: id.to_string(),
                reason: err.to_string(),
            });
            return Err(err);
        }

        let backend = match ComponentBackend::load_with_engine(
            self.engine.clone(),
            &pkg.wasm_bytes,
            &pkg.wasm_digest,
            &self.cache_dir(),
        ) {
            Ok(b) => Arc::new(b),
            Err(e) => {
                let _ = self.events.send(PluginEvent::ReloadFailed {
                    id: id.to_string(),
                    reason: e.clone(),
                });
                return Err(ManagerError::Compile(e));
            }
        };
        if let Err(err) = Self::check_backend(&backend, &pkg.manifest) {
            let _ = self.events.send(PluginEvent::ReloadFailed {
                id: id.to_string(),
                reason: err.to_string(),
            });
            return Err(err);
        }

        let snapshot = self.commit_reload(id, expected_reg_id, pkg, source, file_fp, backend, locale)?;
        self.emit_post_commit(&snapshot, true);
        Ok(snapshot)
    }

    /// Explicitly approves all currently declared permissions for [id].
    ///
    /// When [expected_permissions] is provided, approval fails with
    /// [`ManagerError::PermissionsChanged`] if the live manifest changed after
    /// the user reviewed it. Persistence failures roll back the approval and
    /// return an error.
    pub fn approve_permissions(&self, id: &str, locale: &str) -> Result<PluginSnapshot, ManagerError> {
        self.approve_permissions_checked(id, None, None, None, locale)
    }

    pub fn approve_permissions_checked(
        &self,
        id: &str,
        expected_permissions: Option<&[String]>,
        expected_exec_allow: Option<&[String]>,
        expected_http_allow: Option<&[String]>,
        locale: &str,
    ) -> Result<PluginSnapshot, ManagerError> {
        let _commit_guard = self.commit_lock.lock().unwrap_or_else(|e| e.into_inner());
        let (records, next_approved) = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let entry = st
                .plugins
                .get(id)
                .ok_or_else(|| ManagerError::NotFound(id.to_string()))?;
            if let Some(reason) = self.revoked(entry, locale) {
                return Err(ManagerError::Revoked { reason });
            }
            if let Some(expected) = expected_permissions
                && !permission_sets_equal(&entry.manifest.permissions, expected)
            {
                return Err(ManagerError::PermissionsChanged);
            }
            if let Some(expected_allow) = expected_exec_allow
                && !permission_sets_equal(&entry.manifest.exec_allow, expected_allow)
            {
                return Err(ManagerError::PermissionsChanged);
            }
            if let Some(expected_http) = expected_http_allow
                && !permission_sets_equal(&entry.manifest.http_allow, expected_http)
            {
                return Err(ManagerError::PermissionsChanged);
            }
            let next_approved = entry.manifest.permissions.clone();
            let mut records = st.records();
            if let Some(rec) = records.iter_mut().find(|r| r.id == id) {
                rec.approved_permissions = next_approved.clone();
            }
            (records, next_approved)
        };
        // Persist BEFORE mutating live state or emitting PermissionsChanged.
        self.write_registry_records(records)?;

        let snapshot = {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let entry = st
                .plugins
                .get_mut(id)
                .ok_or_else(|| ManagerError::NotFound(id.to_string()))?;
            entry.approved_permissions = next_approved;
            self.snapshot_of(entry, locale)
        };
        self.probe_scheduler
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove_plugin(id);
        self.forget_hook_rate(id);
        let _ = self.events.send(PluginEvent::PermissionsChanged {
            id: id.to_string(),
            pending: vec![],
        });
        Ok(snapshot)
    }

    fn emit_post_commit(&self, snapshot: &PluginSnapshot, was_existing: bool) {
        let _ = self.events.send(if was_existing {
            PluginEvent::Reloaded {
                id: snapshot.id.clone(),
                generation: snapshot.generation,
            }
        } else {
            PluginEvent::Installed {
                id: snapshot.id.clone(),
                generation: snapshot.generation,
            }
        });
        if !snapshot.pending_permissions.is_empty() {
            let _ = self.events.send(PluginEvent::PermissionsChanged {
                id: snapshot.id.clone(),
                pending: snapshot.pending_permissions.clone(),
            });
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn commit_install(
        &self,
        pkg: LoadedPackage,
        source: PluginSource,
        file_fp: Option<(u64, u128)>,
        backend: Arc<ComponentBackend>,
        locale: &str,
        approve_permissions: bool,
        pre_approved_permissions: Option<&[String]>,
        initial_enabled: Option<bool>,
    ) -> Result<(PluginSnapshot, bool), ManagerError> {
        let _commit_guard = self.commit_lock.lock().unwrap_or_else(|e| e.into_inner());
        self.commit_install_locked(
            pkg,
            source,
            file_fp,
            backend,
            locale,
            approve_permissions,
            pre_approved_permissions,
            initial_enabled,
            None,
            None,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn commit_install_locked(
        &self,
        pkg: LoadedPackage,
        source: PluginSource,
        file_fp: Option<(u64, u128)>,
        backend: Arc<ComponentBackend>,
        locale: &str,
        approve_permissions: bool,
        pre_approved_permissions: Option<&[String]>,
        initial_enabled: Option<bool>,
        expected_state: Option<&ExpectedInstallState>,
        rollback: Option<&[String]>,
    ) -> Result<(PluginSnapshot, bool), ManagerError> {
        let id = pkg.manifest.id();
        let (records, generation, enabled, approved_permissions, previous, rolled_back_from) = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            check_expected_state(&st, &id, expected_state)?;
            let prev = st.plugins.get(&id);
            Self::check_publisher_replacement(&st, &pkg, matches!(source, PluginSource::DevDir { .. }))?;
            let previous = prev.and_then(|p| match (&p.source, &source) {
                (PluginSource::Installed { file: old }, PluginSource::Installed { file: new })
                    if old == new
                        || (p.content_digest == pkg.content_digest
                            && p.wasm_digest == pkg.wasm_digest
                            && p.signer == pkg.signer
                            && p.publisher_key == pkg.publisher_key) =>
                {
                    p.previous.clone()
                }
                // One it could not go back to (its publisher changed) is not kept.
                (PluginSource::Installed { file }, PluginSource::Installed { file: new })
                    if replaces(pkg.signer.as_deref(), p.signer.as_deref())
                        && same_publisher_key(pkg.publisher_key.as_deref(), p.publisher_key.as_deref()) =>
                {
                    // Nor one that was withdrawn: the version before it is, unless
                    // that is what takes its place.
                    if self.revoked(p, locale).is_some() {
                        p.previous.clone().filter(|old| {
                            old.file != *new
                                && !(old.content_digest == pkg.content_digest
                                    && old.wasm_digest == pkg.wasm_digest
                                    && old.signer == pkg.signer
                                    && old.publisher_key == pkg.publisher_key)
                        })
                    } else {
                        Some(PreviousPackage {
                            version: p.manifest.version.clone(),
                            file: file.clone(),
                            approved_permissions: p.effective_permissions(),
                            signer: p.signer.clone(),
                            publisher_key: p.publisher_key.clone(),
                            content_digest: p.content_digest.clone(),
                            wasm_digest: p.wasm_digest.clone(),
                        })
                    }
                }
                _ => None,
            });
            let rolled_back_from = rollback.and_then(|_| prev.map(|p| p.manifest.version.clone()));
            let (generation, enabled, prev_approved, prev_exec_allow, prev_http_allow) = match prev {
                Some(p) => (
                    p.generation + 1,
                    p.enabled || p.tripped.is_some() || p.withdrawn,
                    p.approved_permissions.clone(),
                    Some(p.manifest.exec_allow.as_slice()),
                    Some(p.manifest.http_allow.as_slice()),
                ),
                None => match st.unresolved.get(&id) {
                    Some(u) => (
                        1,
                        u.record.enabled || u.record.tripped.is_some() || u.record.withdrawn,
                        if u.signer_verified {
                            u.record.approved_permissions.clone()
                        } else {
                            Vec::new()
                        },
                        Some(
                            u.record
                                .cached_meta
                                .as_ref()
                                .map(|m| m.manifest.exec_allow.as_slice())
                                .unwrap_or(&[]),
                        ),
                        Some(
                            u.record
                                .cached_meta
                                .as_ref()
                                .map(|m| m.manifest.http_allow.as_slice())
                                .unwrap_or(&[]),
                        ),
                    ),
                    None => (
                        1,
                        initial_enabled.unwrap_or(true),
                        pre_approved_permissions
                            .map(|grants| grants.to_vec())
                            .unwrap_or_default(),
                        None,
                        None,
                    ),
                },
            };
            let approved_permissions = if approve_permissions {
                pkg.manifest.permissions.clone()
            } else if let Some(approved) = rollback {
                let approved_set: BTreeSet<&str> = approved.iter().map(String::as_str).collect();
                pkg.manifest
                    .permissions
                    .iter()
                    .filter(|p| approved_set.contains(p.as_str()))
                    .cloned()
                    .collect()
            } else {
                filter_retained_permissions(
                    prev_approved,
                    &pkg.manifest.permissions,
                    prev_exec_allow,
                    &pkg.manifest.exec_allow,
                    prev_http_allow,
                    &pkg.manifest.http_allow,
                )
            };
            let mut by_id: BTreeMap<String, RegistryRecord> = st
                .unresolved
                .iter()
                .map(|(k, u)| (k.clone(), u.record.clone()))
                .collect();
            for (k, p) in &st.plugins {
                by_id.insert(k.clone(), p.to_record());
            }
            let has_native_ui = backend.has_native_ui();
            let has_server_card = backend.has_server_card();
            let has_probes = backend.has_probes();
            let has_hooks = backend.has_hooks();
            let methods = backend.exported_methods();
            let cached_meta = match &source {
                PluginSource::Installed { .. } => file_fp.map(|(len, mtime)| CachedPluginMeta {
                    schema_version: CACHED_META_SCHEMA_VERSION,
                    runtime_abi: CACHED_META_RUNTIME_ABI.to_string(),
                    manifest: pkg.manifest.clone(),
                    wasm_digest: pkg.wasm_digest.clone(),
                    content_digest: pkg.content_digest.clone(),
                    has_web_ui: pkg.has_web_ui,
                    has_native_ui,
                    has_server_card,
                    has_probes,
                    has_hooks,
                    methods: methods.clone(),
                    file_len: Some(len),
                    file_mtime_ns: Some(mtime),
                }),
                PluginSource::DevDir { .. } => None,
            };
            by_id.insert(
                id.clone(),
                RegistryRecord {
                    id: id.clone(),
                    source: source.clone(),
                    enabled,
                    tripped: None,
                    withdrawn: false,
                    previous: previous.clone(),
                    rolled_back_from: rolled_back_from.clone(),
                    approved_permissions: approved_permissions.clone(),
                    signer: pkg.signer.clone(),
                    publisher_key: pkg.publisher_key.clone(),
                    cached_meta,
                },
            );
            (
                by_id.into_values().collect(),
                generation,
                enabled,
                approved_permissions,
                previous,
                rolled_back_from,
            )
        };

        // Persist registry BEFORE committing live state so failures leave the
        // previous registration and archive completely untouched.
        self.write_registry_records(records)?;

        let kept_fsba: Vec<PathBuf> = match &source {
            PluginSource::Installed { file } => Some(file.clone()),
            PluginSource::DevDir { .. } => None,
        }
        .into_iter()
        .chain(previous.as_ref().map(|p| p.file.clone()))
        .collect();
        let mut stale_fsba: Vec<PathBuf> = Vec::new();
        let mut evict_digest: Option<String> = None;
        let old_cancel: Option<watch::Sender<bool>>;
        let old_backend: Option<Arc<ComponentBackend>>;
        let was_existing: bool;
        let snapshot: PluginSnapshot;

        {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let prev_unresolved = st.unresolved.remove(&id);
            let prev = st.plugins.remove(&id);
            was_existing = prev.is_some();
            let old_digest = match prev {
                Some(p) => {
                    if let PluginSource::Installed { file } = p.source {
                        stale_fsba.push(file);
                    }
                    stale_fsba.extend(p.previous.map(|p| p.file));
                    old_cancel = Some(p.scope_cancel);
                    old_backend = p.backend.get_loaded();
                    Some(p.wasm_digest)
                }
                None => {
                    if let Some(u) = prev_unresolved {
                        if let PluginSource::Installed { file } = u.record.source {
                            stale_fsba.push(file);
                        }
                        stale_fsba.extend(u.record.previous.map(|p| p.file));
                    }
                    old_cancel = None;
                    old_backend = None;
                    None
                }
            };

            let reg_id = st.alloc_reg_id();
            let (tx, _) = watch::channel(false);
            let has_native_ui = backend.has_native_ui();
            let has_server_card = backend.has_server_card();
            let has_probes = backend.has_probes();
            let has_hooks = backend.has_hooks();
            let methods = backend.exported_methods();
            let lazy = Arc::new(LazyBackend::ready(
                backend,
                self.engine.clone(),
                self.cache_dir(),
                source.clone(),
                id.clone(),
                pkg.signer.clone(),
                pkg.publisher_key.clone(),
                pkg.wasm_digest.clone(),
                pkg.content_digest.clone(),
                pkg.manifest.permissions.clone(),
            ));
            let entry = LivePlugin {
                reg_id,
                manifest: pkg.manifest,
                source,
                file_fingerprint: file_fp,
                signer: pkg.signer,
                publisher_key: pkg.publisher_key,
                wasm_digest: pkg.wasm_digest,
                content_digest: pkg.content_digest,
                has_web_ui: pkg.has_web_ui,
                has_native_ui,
                has_server_card,
                has_probes,
                has_hooks,
                methods,
                enabled,
                enable_epoch: 1,
                breaker: Breaker::default(),
                tripped: None,
                withdrawn: false,
                previous,
                rolled_back_from,
                approved_permissions,
                generation,
                backend: lazy,
                probe_defs: None,
                subscribed_hooks: None,
                hook_retry_after: None,
                hook_failures: 0,
                scope_cancel: tx,
            };
            snapshot = self.snapshot_of(&entry, locale);
            st.plugins.insert(id, entry);

            if let Some(old) = old_digest
                && !st.plugins.values().any(|p| p.wasm_digest == old)
            {
                evict_digest = Some(old);
            }
        }

        if let Some(cancel_tx) = old_cancel {
            let _ = cancel_tx.send(true);
        }
        if let Some(old_be) = old_backend {
            old_be.trim_idle(std::time::Duration::ZERO);
        }
        if !snapshot.enabled || !snapshot.approved_permissions.iter().any(|p| p == "metrics") {
            self.metrics.remove_plugin(&snapshot.id);
        }
        self.probe_scheduler
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove_plugin(&snapshot.id);
        self.forget_hook_rate(&snapshot.id);
        if let Some(old) = evict_digest {
            remove_cached_component(&old, &self.cache_dir());
        }
        for path in stale_fsba.iter().filter(|path| !kept_fsba.contains(path)) {
            let _ = std::fs::remove_file(path);
        }
        Ok((snapshot, was_existing))
    }

    #[allow(clippy::too_many_arguments)]
    fn commit_reload(
        &self,
        id: &str,
        expected_reg_id: u64,
        pkg: LoadedPackage,
        source: PluginSource,
        file_fp: Option<(u64, u128)>,
        backend: Arc<ComponentBackend>,
        locale: &str,
    ) -> Result<PluginSnapshot, ManagerError> {
        let _commit_guard = self.commit_lock.lock().unwrap_or_else(|e| e.into_inner());
        let new_digest = pkg.wasm_digest.clone();

        let (records, approved_permissions, next_previous, stale_previous_file) = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let Some(prev) = st.plugins.get(id) else {
                let evict = !st.plugins.values().any(|p| p.wasm_digest == new_digest);
                drop(st);
                if evict {
                    remove_cached_component(&new_digest, &self.cache_dir());
                }
                return Err(ManagerError::NotFound(id.to_string()));
            };
            if prev.reg_id != expected_reg_id || prev.source != source {
                let evict = !st.plugins.values().any(|p| p.wasm_digest == new_digest);
                drop(st);
                if evict {
                    remove_cached_component(&new_digest, &self.cache_dir());
                }
                return Err(ManagerError::Superseded(id.to_string()));
            }
            if matches!(source, PluginSource::Installed { .. })
                && let Some(reason) = self.revoked_reason(&pkg.manifest, pkg.publisher_key.as_deref(), locale)
            {
                let evict = !st.plugins.values().any(|p| p.wasm_digest == new_digest);
                drop(st);
                if evict {
                    remove_cached_component(&new_digest, &self.cache_dir());
                }
                return Err(ManagerError::Revoked { reason });
            }
            Self::check_publisher_replacement(&st, &pkg, matches!(source, PluginSource::DevDir { .. }))?;
            let keep_previous = replaces(pkg.signer.as_deref(), prev.signer.as_deref())
                && same_publisher_key(pkg.publisher_key.as_deref(), prev.publisher_key.as_deref());
            let (next_previous, stale_previous_file) = if keep_previous {
                (prev.previous.clone(), None)
            } else {
                let stale = prev.previous.as_ref().and_then(|old| match &source {
                    PluginSource::Installed { file } if *file == old.file => None,
                    _ => Some(old.file.clone()),
                });
                (None, stale)
            };

            // Never silently escalate permissions, `execAllow`, or `httpAllow` during a reload.
            let approved_permissions = filter_retained_permissions(
                prev.approved_permissions.iter().cloned(),
                &pkg.manifest.permissions,
                Some(prev.manifest.exec_allow.as_slice()),
                &pkg.manifest.exec_allow,
                Some(prev.manifest.http_allow.as_slice()),
                &pkg.manifest.http_allow,
            );
            let mut records = st.records();
            if let Some(rec) = records.iter_mut().find(|r| r.id == id) {
                // New code: what the old one did is not its fault.
                rec.enabled |= rec.tripped.take().is_some() || std::mem::take(&mut rec.withdrawn);
                rec.approved_permissions = approved_permissions.clone();
                rec.signer = pkg.signer.clone();
                rec.publisher_key = pkg.publisher_key.clone();
                rec.previous = next_previous.clone();
                rec.cached_meta = match &source {
                    PluginSource::Installed { .. } => file_fp.map(|(len, mtime)| CachedPluginMeta {
                        schema_version: CACHED_META_SCHEMA_VERSION,
                        runtime_abi: CACHED_META_RUNTIME_ABI.to_string(),
                        manifest: pkg.manifest.clone(),
                        wasm_digest: pkg.wasm_digest.clone(),
                        content_digest: pkg.content_digest.clone(),
                        has_web_ui: pkg.has_web_ui,
                        has_native_ui: backend.has_native_ui(),
                        has_server_card: backend.has_server_card(),
                        has_probes: backend.has_probes(),
                        has_hooks: backend.has_hooks(),
                        methods: backend.exported_methods(),
                        file_len: Some(len),
                        file_mtime_ns: Some(mtime),
                    }),
                    PluginSource::DevDir { .. } => None,
                };
            }
            (records, approved_permissions, next_previous, stale_previous_file)
        };

        self.write_registry_records(records)?;

        let mut evict_digest: Option<String> = None;
        let old_cancel: watch::Sender<bool>;
        let old_backend: Option<Arc<ComponentBackend>>;
        let snapshot: PluginSnapshot;

        {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let prev = st
                .plugins
                .remove(id)
                .ok_or_else(|| ManagerError::NotFound(id.to_string()))?;
            old_cancel = prev.scope_cancel;
            old_backend = prev.backend.get_loaded();
            let old_digest = prev.wasm_digest;

            let (tx, _) = watch::channel(false);
            let has_native_ui = backend.has_native_ui();
            let has_server_card = backend.has_server_card();
            let has_probes = backend.has_probes();
            let has_hooks = backend.has_hooks();
            let methods = backend.exported_methods();
            let lazy = Arc::new(LazyBackend::ready(
                backend,
                self.engine.clone(),
                self.cache_dir(),
                source.clone(),
                id.to_string(),
                pkg.signer.clone(),
                pkg.publisher_key.clone(),
                pkg.wasm_digest.clone(),
                pkg.content_digest.clone(),
                pkg.manifest.permissions.clone(),
            ));
            let entry = LivePlugin {
                reg_id: prev.reg_id,
                manifest: pkg.manifest,
                source,
                file_fingerprint: file_fp,
                signer: pkg.signer,
                publisher_key: pkg.publisher_key,
                wasm_digest: pkg.wasm_digest,
                content_digest: pkg.content_digest,
                has_web_ui: pkg.has_web_ui,
                has_native_ui,
                has_server_card,
                has_probes,
                has_hooks,
                methods,
                enabled: prev.enabled || prev.tripped.is_some() || prev.withdrawn,
                enable_epoch: 1,
                breaker: Breaker::default(),
                tripped: None,
                withdrawn: false,
                previous: next_previous,
                rolled_back_from: prev.rolled_back_from,
                approved_permissions,
                generation: prev.generation + 1,
                backend: lazy,
                probe_defs: None,
                subscribed_hooks: None,
                hook_retry_after: None,
                hook_failures: 0,
                scope_cancel: tx,
            };
            snapshot = self.snapshot_of(&entry, locale);
            st.plugins.insert(id.to_string(), entry);

            if !st.plugins.values().any(|p| p.wasm_digest == old_digest) {
                evict_digest = Some(old_digest);
            }
        }

        let _ = old_cancel.send(true);
        if let Some(old_be) = old_backend {
            old_be.trim_idle(std::time::Duration::ZERO);
        }
        if let Some(stale) = stale_previous_file {
            let _ = std::fs::remove_file(stale);
        }
        if !snapshot.enabled || !snapshot.approved_permissions.iter().any(|p| p == "metrics") {
            self.metrics.remove_plugin(&snapshot.id);
        }
        self.probe_scheduler
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove_plugin(&snapshot.id);
        self.forget_hook_rate(&snapshot.id);
        if let Some(old) = evict_digest {
            remove_cached_component(&old, &self.cache_dir());
        }
        Ok(snapshot)
    }

    /// Turns [id] on or off for its owner; what ServerBox withdrew stays off, the
    /// reason in [locale].
    pub fn set_enabled(&self, id: &str, enabled: bool, locale: &str) -> Result<(), ManagerError> {
        self.switch(id, enabled, Off::Asked, None, locale)
    }

    /// Counts how a call of [id]'s [identity] ended, and turns the plugin off
    /// once it keeps failing ([`crate::breaker`]).
    fn note_outcome(
        &self,
        id: &str,
        identity: CallIdentity,
        entry: ExportKind,
        outcome: Result<(), &InvokeError>,
    ) {
        let tripped = {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            match st.plugins.get_mut(id) {
                Some(p) if p.call_identity() == identity && p.enabled => {
                    p.breaker.record(entry, outcome)
                }
                _ => None,
            }
        };
        if let Some(tripped) = tripped {
            eprintln!("[sbm_app_runtime] {id} turned off: {tripped:?}");
            // Its registration, generation, or enabled lifetime may have moved on.
            if let Err(e) = off_worker(|| self.switch(id, false, Off::Tripped(tripped), Some(identity), "en")) {
                eprintln!("[sbm_app_runtime] turning {id} off failed: {e}");
            }
        }
    }

    /// Turns [id] on or off, for [why]. Only [identity] when named: nothing
    /// for a later registration, reload, or re-enable.
    fn switch(
        &self,
        id: &str,
        enabled: bool,
        why: Off,
        identity: Option<CallIdentity>,
        locale: &str,
    ) -> Result<(), ManagerError> {
        let _commit_guard = self.commit_lock.lock().unwrap_or_else(|e| e.into_inner());
        let records = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let entry = st
                .plugins
                .get(id)
                .ok_or_else(|| ManagerError::NotFound(id.to_string()))?;
            if entry.enabled == enabled
                || identity.is_some_and(|expected| expected != entry.call_identity())
            {
                return Ok(());
            }
            // Under the lock a list of withdrawn packages comes into force with.
            if enabled && let Some(reason) = self.revoked(entry, locale) {
                return Err(ManagerError::Revoked { reason });
            }
            let mut records = st.records();
            if let Some(rec) = records.iter_mut().find(|r| r.id == id) {
                why.record(rec, enabled);
            }
            records
        };
        // Ordinary user toggles persist before mutating live state. An
        // automatic circuit-breaker trip must still halt the live plugin even
        // if disk persistence fails (e.g. disk full), so a failing plugin
        // cannot keep running; subsequent writes persist the updated state.
        let persist_err = match self.write_registry_records(records) {
            Ok(()) => None,
            Err(e) if why.tripped().is_some() && !enabled => Some(e),
            Err(e) => return Err(e),
        };
        self.apply_switch(id, enabled, why);
        match persist_err {
            Some(e) => Err(e),
            None => Ok(()),
        }
    }

    /// [`Self::switch`] for the running plugin, once it is written.
    fn apply_switch(&self, id: &str, enabled: bool, why: Off) {
        let disabled_cleanup = {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let Some(entry) = st.plugins.get_mut(id) else { return };
            entry.enabled = enabled;
            entry.enable_epoch = entry.enable_epoch.wrapping_add(1);
            entry.tripped = why.tripped();
            entry.withdrawn = why.withdrawn();
            entry.breaker = Breaker::default();
            entry.hook_retry_after = None;
            entry.hook_failures = 0;
            if !enabled {
                Some((entry.scope_cancel.clone(), entry.backend.get_loaded()))
            } else {
                entry.scope_cancel = watch::channel(false).0;
                None
            }
        };
        if let Some((tx, backend)) = disabled_cleanup {
            let _ = tx.send(true);
            if let Some(be) = backend {
                be.trim_idle(std::time::Duration::ZERO);
            }
            self.metrics.remove_plugin(id);
            self.probe_scheduler
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove_plugin(id);
            self.forget_hook_rate(id);
        }
        let _ = self.events.send(PluginEvent::Toggled {
            id: id.to_string(),
            enabled,
        });
    }

    pub fn remove(&self, id: &str) -> Result<(), ManagerError> {
        let _commit_guard = self.commit_lock.lock().unwrap_or_else(|e| e.into_inner());
        let (records, is_live) = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let is_live = st.plugins.contains_key(id);
            let is_unresolved = st.unresolved.contains_key(id);
            if !is_live && !is_unresolved {
                return Err(ManagerError::NotFound(id.to_string()));
            }
            let mut records = st.records();
            records.retain(|r| r.id != id);
            (records, is_live)
        };
        self.write_registry_records(records)?;

        let (removed, evict_digest) = {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let unresolved = st.unresolved.remove(id);
            if !is_live {
                let evict = unresolved.as_ref().and_then(|u| {
                    let digest = u.record.cached_meta.as_ref()?.wasm_digest.clone();
                    if st.plugins.values().any(|p| p.wasm_digest == digest)
                        || st
                            .unresolved
                            .values()
                            .any(|other| other.record.cached_meta.as_ref().map(|m| m.wasm_digest.as_str()) == Some(digest.as_str()))
                    {
                        None
                    } else {
                        Some(digest)
                    }
                });
                drop(st);
                self.metrics.remove_plugin(id);
                self.probe_scheduler
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .remove_plugin(id);
                self.forget_hook_rate(id);
                if let Some(digest) = evict {
                    remove_cached_component(&digest, &self.cache_dir());
                }
                if let Some(u) = unresolved {
                    if let PluginSource::Installed { file } = u.record.source {
                        let _ = std::fs::remove_file(file);
                    }
                    if let Some(previous) = u.record.previous {
                        let _ = std::fs::remove_file(previous.file);
                    }
                }
                let _ = self.events.send(PluginEvent::Removed { id: id.to_string() });
                return Ok(());
            }
            let removed = st
                .plugins
                .remove(id)
                .ok_or_else(|| ManagerError::NotFound(id.to_string()))?;
            let evict = if st.plugins.values().any(|p| p.wasm_digest == removed.wasm_digest)
                || st.unresolved.values().any(|u| {
                    u.record.cached_meta.as_ref().map(|m| m.wasm_digest.as_str())
                        == Some(removed.wasm_digest.as_str())
                })
            {
                None
            } else {
                Some(removed.wasm_digest.clone())
            };
            (removed, evict)
        };
        let _ = removed.scope_cancel.send(true);
        if let Some(be) = removed.backend.get_loaded() {
            be.trim_idle(std::time::Duration::ZERO);
        }
        self.metrics.remove_plugin(id);
        self.probe_scheduler
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove_plugin(id);
        self.forget_hook_rate(id);
        if let Some(digest) = evict_digest {
            remove_cached_component(&digest, &self.cache_dir());
        }
        if let PluginSource::Installed { file } = removed.source {
            let _ = std::fs::remove_file(file);
        }
        if let Some(previous) = removed.previous {
            let _ = std::fs::remove_file(previous.file);
        }
        let _ = self.events.send(PluginEvent::Removed { id: id.to_string() });
        Ok(())
    }

    /// Returns a snapshot of a single loaded plugin by [id], if present.
    pub fn get(&self, id: &str, locale: &str) -> Option<PluginSnapshot> {
        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.plugins.get(id).map(|entry| self.snapshot_of(entry, locale))
    }

    pub fn list(&self, locale: &str) -> Vec<PluginSnapshot> {
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .plugins
            .values()
            .map(|p| self.snapshot_of(p, locale))
            .collect()
    }

    /// Whether [id] is currently installed OR tracked as an unresolved record
    /// in the registry.
    pub fn has_known_id(&self, id: &str) -> bool {
        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.plugins.contains_key(id) || st.unresolved.contains_key(id)
    }

    /// Whether [id] is currently loaded OR tracked as an unresolved local
    /// development directory (e.g. a dev mount on an unmounted volume).
    ///
    /// Unlike [`Self::has_known_id`], this returns `false` for broken or
    /// outdated `Installed` `.fsba` records so bundled plugin seeding can
    /// recover them across host WIT upgrades.
    pub fn has_live_or_unresolved_dev(&self, id: &str) -> bool {
        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.plugins.contains_key(id)
            || matches!(
                st.unresolved.get(id),
                Some(u) if matches!(u.record.source, PluginSource::DevDir { .. })
            )
    }

    /// Returns whether [id] currently holds [permission] as an approved,
    /// manifest-declared permission.
    pub fn has_approved_permission(&self, id: &str, permission: &str) -> bool {
        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.plugins
            .get(id)
            .is_some_and(|p| p.effective_permissions().iter().any(|x| x == permission))
    }

    /// The settings [id]'s installed version declares.
    pub fn settings(&self, id: &str) -> Result<Vec<SettingDef>, ManagerError> {
        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let entry = st.plugins.get(id).ok_or_else(|| ManagerError::NotFound(id.to_string()))?;
        Ok(entry.manifest.settings.clone())
    }

    /// What [id]'s calls used since it was loaded, none before its first, and the
    /// probes it is known to run.
    pub fn usage(&self, id: &str) -> Result<(Option<Usage>, Vec<ProbeDef>), ManagerError> {
        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let entry = st.plugins.get(id).ok_or_else(|| ManagerError::NotFound(id.to_string()))?;
        Ok((entry.backend.get_loaded().map(|b| b.usage()), entry.probe_defs.clone().unwrap_or_default()))
    }

    /// The commands [id]'s installed version declares.
    pub fn commands(&self, id: &str) -> Result<Vec<CommandDef>, ManagerError> {
        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let entry = st.plugins.get(id).ok_or_else(|| ManagerError::NotFound(id.to_string()))?;
        Ok(entry.manifest.commands.clone())
    }

    /// Runs [call]'s command of [id] on the host [make_host] makes; what it has
    /// to say.
    pub async fn run_command<F>(
        &self,
        id: &str,
        call: &CommandCall,
        make_host: F,
        caller_cancel: Option<watch::Receiver<bool>>,
    ) -> Result<Option<String>, CommandFailure>
    where
        F: FnOnce(&InvocationPolicy, watch::Receiver<bool>) -> Arc<dyn AppHost>,
    {
        let params = params_of(&self.commands(id)?, call)?;
        let (said, _) = self
            .invoke_cancellable_with_host(id, ExportKind::Command, "run", &params, make_host, caller_cancel)
            .await?;
        Ok(said.as_str().map(str::to_string))
    }

    /// Returns the manifest `execAllow` list for [id], if loaded.
    pub fn exec_allow(&self, id: &str) -> Vec<String> {
        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.plugins
            .get(id)
            .map(|p| p.manifest.exec_allow.clone())
            .unwrap_or_default()
    }

    /// Returns the manifest `httpAllow` list for [id], if loaded.
    pub fn http_allow(&self, id: &str) -> Vec<String> {
        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.plugins
            .get(id)
            .map(|p| p.manifest.http_allow.clone())
            .unwrap_or_default()
    }

    /// Evicts idle resident Wasmtime Stores older than [max_age] across all
    /// loaded plugins (or all idle Stores when `max_age` is zero).
    pub fn trim_idle_instances(&self, max_age: std::time::Duration) -> usize {
        let backends: Vec<Arc<ComponentBackend>> = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            st.plugins
                .values()
                .filter_map(|p| p.backend.get_loaded())
                .collect()
        };
        backends.iter().map(|b| b.trim_idle(max_age)).sum()
    }

    pub async fn invoke(
        &self,
        id: &str,
        kind: ExportKind,
        method: &str,
        args: &Value,
        host: Arc<dyn AppHost>,
    ) -> Result<Value, InvokeFailure> {
        self.invoke_cancellable(id, kind, method, args, host, None).await
    }

    /// Invokes an exported method while cancelling immediately when either the
    /// plugin scope reloads/removes OR [caller_cancel] fires.
    pub async fn invoke_cancellable(
        &self,
        id: &str,
        kind: ExportKind,
        method: &str,
        args: &Value,
        host: Arc<dyn AppHost>,
        caller_cancel: Option<watch::Receiver<bool>>,
    ) -> Result<Value, InvokeFailure> {
        let (val, _) = self
            .invoke_cancellable_with_host(id, kind, method, args, |_, _| host, caller_cancel)
            .await?;
        Ok(val)
    }

    /// Invokes an exported method after capturing `backend`, effective
    /// permissions, `execAllow`, `httpAllow`, and cancellation scope from a
    /// single registration snapshot so concurrent hot-reloads can never mix
    /// policy from one generation with code from another.
    pub async fn invoke_cancellable_with_host<F>(
        &self,
        id: &str,
        kind: ExportKind,
        method: &str,
        args: &Value,
        make_host: F,
        caller_cancel: Option<watch::Receiver<bool>>,
    ) -> Result<(Value, InvocationPolicy), InvokeFailure>
    where
        F: FnOnce(&InvocationPolicy, watch::Receiver<bool>) -> Arc<dyn AppHost>,
    {
        let (lazy_backend, policy, scope_rx, identity) = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let entry = st
                .plugins
                .get(id)
                .ok_or_else(|| InvokeFailure::Manager(ManagerError::NotFound(id.to_string())))?;
            if !entry.enabled {
                return Err(InvokeFailure::Manager(ManagerError::Disabled(id.to_string())));
            }
            (
                entry.backend.clone(),
                entry.policy(),
                entry.scope_cancel.subscribe(),
                entry.call_identity(),
            )
        };

        let (cancel_rx, _merge_guard) = merge_cancel_receivers(scope_rx.clone(), caller_cancel);
        let host = make_host(&policy, cancel_rx.clone());
        let backend =
            Self::resolve_backend_cancellable(lazy_backend, scope_rx, cancel_rx.clone()).await?;

        let outcome = backend
            .invoke(kind, method, args, policy.permissions.clone(), host, Some(cancel_rx))
            .await;
        self.note_outcome(id, identity, kind, outcome.as_ref().map(|_| ()));
        Ok((outcome.map_err(InvokeFailure::Invoke)?, policy))
    }

    fn cache_discovered_hooks(
        &self,
        id: &str,
        reg_id: u64,
        generation: u64,
        validated: Vec<HookKind>,
    ) {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(entry) = st.plugins.get_mut(id)
            && entry.reg_id == reg_id
            && entry.generation == generation
        {
            entry.subscribed_hooks = Some(validated);
            entry.hook_retry_after = None;
            entry.hook_failures = 0;
        }
    }

    fn record_hook_discovery_failure(&self, id: &str, identity: CallIdentity, now: Instant) {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(entry) = st.plugins.get_mut(id)
            && entry.call_identity() == identity
            && entry.subscribed_hooks.is_none()
        {
            entry.hook_failures = entry.hook_failures.saturating_add(1);
            entry.hook_retry_after = Some(now + discovery_backoff(entry.hook_failures));
        }
    }

    async fn query_plugin_hooks(
        backend: &ComponentBackend,
        cancel_rx: watch::Receiver<bool>,
    ) -> Result<Vec<HookKind>, InvokeError> {
        let host: Arc<dyn AppHost> = Arc::new(PureSpecHost);
        backend.hooks_subscribed(Vec::new(), host, Some(cancel_rx)).await
    }

    /// Takes in what [id] answered about its subscriptions, or that its backend
    /// did not load ([answer] is none): kept, or asked again later.
    fn note_hook_discovery(
        &self,
        id: &str,
        identity: CallIdentity,
        answer: Option<Result<Vec<HookKind>, InvokeError>>,
    ) {
        if let Some(answer) = &answer {
            self.note_outcome(id, identity, ExportKind::Hook, answer.as_ref().map(|_| ()));
        }
        match answer.and_then(settle_subscription) {
            Some(kinds) => self.cache_discovered_hooks(id, identity.reg_id, identity.generation, kinds),
            None => self.record_hook_discovery_failure(id, identity, Instant::now()),
        }
    }

    /// Populates cached `sbm:app/hooks.subscribed()` declarations concurrently
    /// for every enabled hook-exporting plugin whose generation is uncached.
    pub async fn hydrate_hooks(&self) {
        let now = Instant::now();
        let uncached: Vec<_> = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            st.plugins
                .values()
                .filter(|p| {
                    p.enabled
                        && p.has_hooks
                        && p.subscribed_hooks.is_none()
                        && p.hook_retry_after.is_none_or(|t| now >= t)
                })
                .map(|p| {
                    (
                        p.manifest.id(),
                        p.call_identity(),
                        p.backend.clone(),
                        p.scope_cancel.subscribe(),
                    )
                })
                .collect()
        };
        if uncached.is_empty() {
            return;
        }
        let mut join_set = tokio::task::JoinSet::new();
        let mut task_meta = std::collections::HashMap::with_capacity(uncached.len());
        for (id, identity, lazy_backend, cancel_rx) in uncached {
            let meta = (id.clone(), identity);
            let task_id = join_set
                .spawn(async move {
                    let Ok(backend) = Self::resolve_backend(lazy_backend, cancel_rx.clone()).await
                    else {
                        return (id, identity, None);
                    };
                    let answer = Self::query_plugin_hooks(&backend, cancel_rx).await;
                    (id, identity, Some(answer))
                })
                .id();
            task_meta.insert(task_id, meta);
        }
        while let Some(joined) = join_set.join_next().await {
            match joined {
                Ok((id, identity, answer)) => {
                    self.note_hook_discovery(&id, identity, answer);
                }
                Err(join_err) => {
                    if let Some((id, identity)) = task_meta.remove(&join_err.id()) {
                        eprintln!("[sbm_app_runtime] hook discovery task failed for {id}: {join_err}");
                        self.record_hook_discovery_failure(&id, identity, Instant::now());
                    }
                }
            }
        }
    }

    /// Dispatches a typed lifecycle [`HookEvent`] concurrently to every enabled
    /// plugin that subscribed to `event.kind()`. Cached subscribers begin
    /// delivery immediately without waiting for unrelated uncached discovery,
    /// and failures or timeouts in one plugin never block others.
    pub async fn dispatch_hook<F>(&self, event: &HookEvent, host_for: F) -> Vec<(String, Result<(), InvokeFailure>)>
    where
        F: FnMut(&str) -> Arc<dyn AppHost>,
    {
        self.dispatch_hook_filtered(event, None, host_for).await
    }

    /// Same as [`dispatch_hook`], skipping any plugin IDs listed in [excluded_ids].
    pub async fn dispatch_hook_filtered<F>(
        &self,
        event: &HookEvent,
        excluded_ids: Option<&BTreeSet<String>>,
        mut host_for: F,
    ) -> Vec<(String, Result<(), InvokeFailure>)>
    where
        F: FnMut(&str) -> Arc<dyn AppHost>,
    {
        self.dispatch_hook_filtered_with_policy(event, None, excluded_ids, |id, _, _| host_for(id))
            .await
    }

    fn forget_hook_rate(&self, id: &str) {
        self.hook_rate
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .forget(id);
    }

    /// Same as [`dispatch_hook_filtered`], passing each candidate plugin's
    /// locked [`InvocationPolicy`] and cancellation receiver to [host_for] so
    /// the host bridge is bound to the exact registration running the hook. An
    /// event of one plugin's own ([only]) goes to it alone; one that needs a
    /// permission goes to those approved for it, at a bounded rate.
    pub async fn dispatch_hook_filtered_with_policy<F>(
        &self,
        event: &HookEvent,
        only: Option<&str>,
        excluded_ids: Option<&BTreeSet<String>>,
        mut host_for: F,
    ) -> Vec<(String, Result<(), InvokeFailure>)>
    where
        F: FnMut(&str, &InvocationPolicy, watch::Receiver<bool>) -> Arc<dyn AppHost>,
    {
        let kind = event.kind();
        if kind.is_plugin_own() && only.is_none() {
            return Vec::new();
        }
        let now = Instant::now();
        let candidates: Vec<_> = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            st.plugins
                .values()
                .filter(|p| p.enabled && p.has_hooks)
                .filter(|p| match &p.subscribed_hooks {
                    Some(hooks) => hooks.contains(&kind),
                    None => p.hook_retry_after.is_none_or(|t| now >= t),
                })
                .filter_map(|p| {
                    let id = p.manifest.id();
                    if only.is_some_and(|only| only != id) || excluded_ids.is_some_and(|ex| ex.contains(&id)) {
                        return None;
                    }
                    let policy = p.policy();
                    if !kind.allowed(&policy.permissions) {
                        return None;
                    }
                    Some((
                        id,
                        p.call_identity(),
                        p.backend.clone(),
                        policy,
                        p.subscribed_hooks.clone(),
                        p.scope_cancel.subscribe(),
                    ))
                })
                .collect()
        };
        if candidates.is_empty() {
            return Vec::new();
        }
        let rate_limited = kind.permission().is_some();
        let candidates: Vec<_> = if rate_limited {
            let mut rate = self.hook_rate.lock().unwrap_or_else(|e| e.into_inner());
            let rate_now = Instant::now();
            candidates
                .into_iter()
                .filter(|(id, _, _, _, cached, cancel_rx)| {
                    if *cancel_rx.borrow() {
                        return false;
                    }
                    cached.is_none() || rate.allow(id, kind, rate_now)
                })
                .collect()
        } else {
            candidates
        };
        if candidates.is_empty() {
            return Vec::new();
        }
        let mut join_set = tokio::task::JoinSet::new();
        for (idx, (id, identity, lazy_backend, policy, cached, cancel_rx)) in
            candidates.into_iter().enumerate()
        {
            let host = host_for(&id, &policy, cancel_rx.clone());
            let perms = policy.permissions;
            let ev = event.clone();
            let hook_rate = self.hook_rate.clone();
            join_set.spawn(async move {
                let backend = match Self::resolve_backend(lazy_backend, cancel_rx.clone()).await {
                    Ok(b) => b,
                    Err(e) => {
                        return (idx, id, identity, None, Some(Err(InvokeFailure::Manager(e))));
                    }
                };
                let discovered = if cached.is_none() {
                    let answer = Self::query_plugin_hooks(&backend, cancel_rx.clone()).await;
                    let should_run = answer.as_ref().is_ok_and(|list| list.contains(&kind));
                    if !should_run {
                        return (idx, id, identity, Some(answer), None);
                    }
                    if *cancel_rx.borrow() {
                        return (idx, id, identity, None, None);
                    }
                    if rate_limited
                        && !hook_rate
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .allow(&id, kind, Instant::now())
                    {
                        return (idx, id, identity, Some(answer), None);
                    }
                    Some(answer)
                } else {
                    None
                };
                let res = backend
                    .invoke_hook(&ev, perms, host, Some(cancel_rx))
                    .await
                    .map_err(InvokeFailure::Invoke);
                (idx, id, identity, discovered, Some(res))
            });
        }
        let mut indexed = Vec::new();
        while let Some(joined) = join_set.join_next().await {
            if let Ok((idx, id, identity, discovered, outcome)) = joined {
                if discovered.is_some() {
                    self.note_hook_discovery(&id, identity, discovered);
                }
                if let Some(res) = outcome {
                    match &res {
                        Ok(()) => self.note_outcome(&id, identity, ExportKind::Hook, Ok(())),
                        Err(InvokeFailure::Invoke(e)) => {
                            self.note_outcome(&id, identity, ExportKind::Hook, Err(e))
                        }
                        Err(InvokeFailure::Manager(_)) => {}
                    }
                    indexed.push((idx, id, res));
                }
            }
        }
        indexed.sort_by_key(|(idx, _, _)| *idx);
        indexed.into_iter().map(|(_, id, res)| (id, res)).collect()
    }

    /// Tells each plugin that watches metrics (`watchMetrics`) of those that
    /// changed on [target_id] since it was last told, at most every
    /// [`crate::watch::WATCH_MIN_INTERVAL`].
    pub async fn dispatch_metric_changes<F>(
        &self,
        target_id: &str,
        excluded_ids: Option<&BTreeSet<String>>,
        mut host_for: F,
    ) -> Vec<(String, Result<(), InvokeFailure>)>
    where
        F: FnMut(&str, &InvocationPolicy, watch::Receiver<bool>) -> Arc<dyn AppHost>,
    {
        let kind = HookKind::MetricsChanged;
        let watching: Vec<(String, Vec<String>)> = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            st.plugins
                .iter()
                .filter(|(id, p)| {
                    p.enabled
                        && p.has_hooks
                        && !p.manifest.watch_metrics.is_empty()
                        && p.subscribed_hooks.as_ref().is_none_or(|kinds| kinds.contains(&kind))
                        && kind.allowed(&p.effective_permissions())
                        && excluded_ids.is_none_or(|ex| !ex.contains(*id))
                })
                .map(|(id, p)| (id.clone(), p.manifest.watch_metrics.clone()))
                .collect()
        };
        let mut told = Vec::new();
        for (id, patterns) in watching {
            let keys = self.metrics.watched_changes(&id, target_id, &patterns, Instant::now());
            if keys.is_empty() {
                continue;
            }
            let event = HookEvent::MetricsChanged { server_id: target_id.to_string(), keys };
            told.extend(self.dispatch_hook_filtered_with_policy(&event, Some(&id), excluded_ids, &mut host_for).await);
        }
        told
    }

    /// Asks every enabled plugin approved to guard [action] whether it may be done
    /// to [server_id], all at once: those that object. Titles are in [locale].
    pub async fn guard<F>(
        &self,
        server_id: &str,
        action: &GuardedAction,
        excluded_ids: Option<&BTreeSet<String>>,
        locale: &str,
        mut host_for: F,
    ) -> Vec<Objection>
    where
        F: FnMut(&str, &InvocationPolicy, watch::Receiver<bool>) -> Arc<dyn AppHost>,
    {
        let asked: Vec<_> = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            st.plugins
                .iter()
                .filter(|(id, p)| p.enabled && excluded_ids.is_none_or(|ex| !ex.contains(*id)))
                .filter_map(|(id, p)| {
                    let def = p.manifest.guards.as_ref().filter(|g| g.actions.contains(&action.kind()))?;
                    let policy = p.policy();
                    policy.has_permission(GUARD_PERMISSION).then(|| {
                        let title = p.manifest.title_for(locale);
                        (id.clone(), title, def.clone(), policy, p.backend.clone(), p.scope_cancel.subscribe(), p.call_identity())
                    })
                })
                .collect()
        };
        let params = action.params(server_id);
        let calls = asked
            .into_iter()
            .map(|(id, title, def, policy, backend, scope_rx, identity)| {
                let host = host_for(&id, &policy, scope_rx.clone());
                let (params, wall) = (params.clone(), def.timeout());
                let call = async move {
                    let backend = Self::resolve_backend(backend, scope_rx.clone())
                        .await
                        .map_err(|e| InvokeError::Trap(e.to_string()))?;
                    backend.invoke_with_wall(ExportKind::Guard, "check", &params, policy.permissions, host, Some(scope_rx), wall).await
                };
                ((id, title, def, identity), call)
            })
            .collect();
        ask_all(calls)
            .await
            .into_iter()
            .filter_map(|((id, title, def, identity), answer)| {
                // One that refuses when it fails is not turned off for failing:
                // that would let through what it is there to stop.
                if def.on_failure == OnFailure::Allow {
                    self.note_outcome(&id, identity, ExportKind::Guard, answer.as_ref().map(|_| ()));
                }
                def.objection(&id, &title, answer)
            })
            .collect()
    }

    /// Returns whether at least one enabled plugin exports `sbm:app/probes`.
    pub fn has_any_probe_plugins(&self) -> bool {
        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.plugins
            .values()
            .any(|p| p.enabled && p.has_probes)
    }

    /// Plans due background probes for [target_id] running [target_os] at
    /// [now_ms], lazily caching validated `probes.spec()` per plugin generation.
    pub async fn plan_probes(
        &self,
        target_id: &str,
        target_os: &str,
        focused: bool,
        now_ms: u64,
    ) -> ProbePlan {
        self.plan_probes_filtered(target_id, target_os, focused, now_ms, None)
            .await
    }

    /// Same as [`plan_probes`], skipping discovery and scheduling for plugin
    /// IDs listed in [excluded_ids] (e.g. disallowed by per-server scope).
    pub async fn plan_probes_filtered(
        &self,
        target_id: &str,
        target_os: &str,
        focused: bool,
        now_ms: u64,
        excluded_ids: Option<&BTreeSet<String>>,
    ) -> ProbePlan {
        // 1. Discover any enabled probe plugins whose `spec()` is not yet cached.
        let uncached: Vec<_> = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            st.plugins
                .values()
                .filter(|p| p.enabled && p.has_probes && p.probe_defs.is_none())
                .filter_map(|p| {
                    let id = p.manifest.id();
                    if excluded_ids.is_some_and(|ex| ex.contains(&id)) {
                        return None;
                    }
                    Some((
                        id,
                        p.call_identity(),
                        p.backend.clone(),
                        p.scope_cancel.subscribe(),
                    ))
                })
                .collect()
        };

        if !uncached.is_empty() {
            let mut join_set = tokio::task::JoinSet::new();
            for (id, identity, lazy_backend, cancel_rx) in uncached {
                join_set.spawn(async move {
                    let backend = match Self::resolve_backend(lazy_backend, cancel_rx.clone()).await {
                        Ok(b) => b,
                        Err(
                            ManagerError::Compile(_)
                            | ManagerError::IdMismatch { .. }
                            | ManagerError::PublisherChanged
                            | ManagerError::PublisherKeyChanged { .. }
                            | ManagerError::PermissionsChanged
                            | ManagerError::Package(_),
                        ) => {
                            // Deterministic verification/compilation failure: cache empty
                            // probe set for this generation so server polls do not loop-retry.
                            return (id, identity, Some(Ok(Vec::new())));
                        }
                        Err(_) => return (id, identity, None),
                    };
                    let host: Arc<dyn AppHost> = Arc::new(PureSpecHost);
                    // Leave `probe_defs` unset on runtime/transient failures so
                    // re-enabling or a later tick retries discovery. Cache
                    // `Vec::new()` only for deterministic spec validation errors.
                    let answer = backend.probe_spec(Vec::new(), host, Some(cancel_rx)).await.map(|raw| {
                        validate_probe_defs(&raw).unwrap_or_else(|err| {
                            eprintln!("[sbm_app_runtime] invalid probe_spec for {id}: {err}");
                            Vec::new()
                        })
                    });
                    (id, identity, Some(answer))
                });
            }
            while let Some(joined) = join_set.join_next().await {
                if let Ok((id, identity, Some(answer))) = joined {
                    self.note_outcome(&id, identity, ExportKind::Probe, answer.as_ref().map(|_| ()));
                    let Ok(validated) = answer else { continue };
                    let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                    if let Some(entry) = st.plugins.get_mut(&id)
                        && entry.reg_id == identity.reg_id
                        && entry.generation == identity.generation
                    {
                        entry.probe_defs = Some(validated);
                    }
                }
            }
        }

        // 2. Snapshot registered probes for all enabled plugins.
        let registered: Vec<RegisteredPluginProbes> = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            st.plugins
                .values()
                .filter(|p| p.enabled && p.has_probes)
                .filter_map(|p| {
                    let plugin_id = p.manifest.id();
                    if excluded_ids.is_some_and(|ex| ex.contains(&plugin_id)) {
                        return None;
                    }
                    let probes = p.probe_defs.as_ref()?;
                    if probes.is_empty() {
                        return None;
                    }
                    Some(RegisteredPluginProbes {
                        plugin_id,
                        reg_id: p.reg_id,
                        generation: p.generation,
                        approved_permissions: p.effective_permissions(),
                        probes: probes.clone(),
                    })
                })
                .collect()
        };

        if registered.is_empty() {
            return ProbePlan {
                target_id: target_id.to_string(),
                items: Vec::new(),
            };
        }

        self.probe_scheduler
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .plan_due(target_id, target_os, focused, now_ms, &registered)
    }

    /// Drops scheduled probe timing state for a removed or reconfigured target.
    pub fn remove_probe_target(&self, target_id: &str) {
        self.probe_scheduler
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove_target(target_id);
    }

    /// Delivers collected probe payloads to [id]'s `probes.parse()` export.
    /// When [expected_identity] (`(reg_id, generation)`) is provided and no
    /// longer matches the live plugin registration/generation (e.g. after a
    /// reload or remove+reinstall), returns [`ManagerError::Superseded`].
    pub async fn invoke_probe_parse(
        &self,
        id: &str,
        expected_identity: Option<(u64, u64)>,
        results: &[ProbeResult],
        host: Arc<dyn AppHost>,
        caller_cancel: Option<watch::Receiver<bool>>,
    ) -> Result<(), InvokeFailure> {
        let (lazy_backend, permissions, scope_rx, identity) = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let entry = st
                .plugins
                .get(id)
                .ok_or_else(|| InvokeFailure::Manager(ManagerError::NotFound(id.to_string())))?;
            if !entry.enabled {
                return Err(InvokeFailure::Manager(ManagerError::Disabled(id.to_string())));
            }
            if expected_identity
                .is_some_and(|(reg_id, generation)| entry.reg_id != reg_id || entry.generation != generation)
            {
                return Err(InvokeFailure::Manager(ManagerError::Superseded(id.to_string())));
            }
            (
                entry.backend.clone(),
                entry.effective_permissions(),
                entry.scope_cancel.subscribe(),
                entry.call_identity(),
            )
        };

        let (cancel_rx, _merge_guard) = merge_cancel_receivers(scope_rx.clone(), caller_cancel);
        let backend =
            Self::resolve_backend_cancellable(lazy_backend, scope_rx, cancel_rx.clone()).await?;

        let outcome = backend
            .probe_parse(results, permissions, host, Some(cancel_rx))
            .await;
        self.note_outcome(id, identity, ExportKind::Probe, outcome.as_ref().map(|_| ()));
        outcome.map_err(InvokeFailure::Invoke)
    }

    /// Scans all mounted dev directories and triggers atomic hot reload for
    /// any plugin whose `manifest.json` or `backend.wasm` changed on disk.
    pub fn poll_dev_reloads(&self, locale: &str) -> Vec<String> {
        let candidates: Vec<(String, PathBuf, String)> = {
            let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            st.plugins
                .values()
                .filter_map(|p| match &p.source {
                    PluginSource::DevDir { dir } => {
                        Some((p.manifest.id(), dir.clone(), p.content_digest.clone()))
                    }
                    PluginSource::Installed { .. } => None,
                })
                .collect()
        };
        let mut reloaded = Vec::new();
        for (id, dir, prev_digest) in candidates {
            let Ok(pkg) = load_dev_dir(&dir) else { continue };
            if pkg.content_digest != prev_digest && self.reload(&id, locale).is_ok() {
                reloaded.push(id);
            }
        }
        reloaded
    }

    /// Spawns a background dev-directory watcher that polls mounted plugin
    /// directories every [interval] and triggers atomic hot reloads off the
    /// Tokio worker threads (`spawn_blocking`). Sending `true` or dropping the
    /// returned sender stops the watcher cleanly.
    pub fn spawn_dev_watcher(self: &Arc<Self>, interval: Duration) -> watch::Sender<bool> {
        let (stop_tx, mut stop_rx) = watch::channel(false);
        let mgr = Arc::clone(self);
        tokio::spawn(async move {
            let mut last_fingerprints: BTreeMap<String, [u8; 32]> = BTreeMap::new();
            let mut ticker = tokio::time::interval(interval);
            ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            loop {
                tokio::select! {
                    changed = stop_rx.changed() => {
                        if changed.is_err() || *stop_rx.borrow() {
                            break;
                        }
                    }
                    _ = ticker.tick() => {}
                }
                let dirs: Vec<(String, PathBuf)> = {
                    let st = mgr.state.lock().unwrap_or_else(|e| e.into_inner());
                    st.plugins
                        .values()
                        .filter_map(|p| match &p.source {
                            PluginSource::DevDir { dir } => Some((p.manifest.id(), dir.clone())),
                            PluginSource::Installed { .. } => None,
                        })
                        .collect()
                };
                if dirs.is_empty() {
                    last_fingerprints.clear();
                    // Park with zero polling wakeups until a dev directory is mounted.
                    tokio::select! {
                        changed = stop_rx.changed() => {
                            if changed.is_err() || *stop_rx.borrow() {
                                break;
                            }
                        }
                        _ = mgr.dev_watch_notify.notified() => {}
                    }
                    continue;
                }
                let live_ids: BTreeSet<String> = dirs.iter().map(|(id, _)| id.clone()).collect();
                last_fingerprints.retain(|id, _| live_ids.contains(id));

                let snapshot_prev = last_fingerprints.clone();
                let mgr_bg = Arc::clone(&mgr);
                let updated = tokio::task::spawn_blocking(move || {
                    let mut next = snapshot_prev;
                    for (id, dir) in dirs {
                        let fp = crate::package::fingerprint_dev_dir(&dir);
                        let changed = match next.get(&id) {
                            Some(prev) => *prev != fp,
                            None => false,
                        };
                        next.insert(id.clone(), fp);
                        if changed {
                            let _ = mgr_bg.reload(&id, "en");
                        }
                    }
                    next
                })
                .await;
                if let Ok(next) = updated {
                    last_fingerprints = next;
                }
            }
        });
        stop_tx
    }
}

fn filter_retained_permissions(
    prev_approved: impl IntoIterator<Item = String>,
    declared: &[String],
    prev_exec_allow: Option<&[String]>,
    next_exec_allow: &[String],
    prev_http_allow: Option<&[String]>,
    next_http_allow: &[String],
) -> Vec<String> {
    let declared_set: BTreeSet<&str> = declared.iter().map(String::as_str).collect();
    let exec_allow_widened = prev_exec_allow.is_some_and(|prev| {
        let prev_set: BTreeSet<&str> = prev.iter().map(String::as_str).collect();
        next_exec_allow.iter().any(|entry| !prev_set.contains(entry.as_str()))
    });
    // Widening `httpAllow` — including adding any explicit entry (e.g. `loopback` or
    // `private`) over a previously empty public-only policy, or dropping an explicit
    // restriction back to empty (unrestricted public egress) — revokes `network` so
    // the user reviews and re-approves the expanded outbound scope.
    let http_allow_widened = prev_http_allow.is_some_and(|prev| {
        if prev.is_empty() {
            !next_http_allow.is_empty()
        } else if next_http_allow.is_empty() {
            true
        } else {
            let prev_set: BTreeSet<String> = prev.iter().map(|s| s.to_ascii_lowercase()).collect();
            next_http_allow
                .iter()
                .any(|entry| !prev_set.contains(&entry.to_ascii_lowercase()))
        }
    });
    let mut seen = BTreeSet::new();
    prev_approved
        .into_iter()
        .filter(|p| {
            declared_set.contains(p.as_str())
                && !(exec_allow_widened && p == "exec-argv")
                && !(http_allow_widened && p == "network")
                && seen.insert(p.clone())
        })
        .collect()
}

fn preview_of(pkg: &LoadedPackage, locale: &str) -> PackagePreview {
    PackagePreview {
        id: pkg.manifest.id(),
        version: pkg.manifest.version.clone(),
        title: pkg.manifest.title_for(locale),
        description: pkg.manifest.description_for(locale),
        glyph: pkg.manifest.glyph.clone(),
        tone: pkg.manifest.tone.clone(),
        icon: pkg.manifest.icon.clone(),
        icon_bytes: pkg.icon_bytes.clone(),
        icon_mime: pkg.icon_mime.clone(),
        permissions: pkg.manifest.permissions.clone(),
        exec_allow: pkg.manifest.exec_allow.clone(),
        http_allow: pkg.manifest.http_allow.clone(),
        os: pkg.manifest.os.clone(),
        card_slot: pkg.manifest.card_slot.clone(),
        signer: pkg.signer.clone(),
        publisher_key: pkg.publisher_key.clone(),
        has_web_ui: pkg.has_web_ui,
    }
}

/// Why a command answered nothing.
#[derive(Debug)]
pub enum CommandFailure {
    /// It was not run.
    Refused(CommandError),
    Invoke(InvokeFailure),
}

impl From<CommandError> for CommandFailure {
    fn from(e: CommandError) -> Self {
        Self::Refused(e)
    }
}

impl From<ManagerError> for CommandFailure {
    fn from(e: ManagerError) -> Self {
        Self::Invoke(InvokeFailure::Manager(e))
    }
}

impl From<InvokeFailure> for CommandFailure {
    fn from(e: InvokeFailure) -> Self {
        Self::Invoke(e)
    }
}

/// Effective permissions and allowlists snapshotted under the same registration
/// lock as the component backend and cancellation scope for a single call.
#[derive(Debug, Clone, PartialEq)]
pub struct InvocationPolicy {
    pub permissions: Vec<String>,
    pub exec_allow: Vec<String>,
    pub http_allow: Vec<String>,
    pub settings: Vec<SettingDef>,
}

impl InvocationPolicy {
    pub fn has_permission(&self, permission: &str) -> bool {
        self.permissions.iter().any(|p| p == permission)
    }
}

#[derive(Debug)]
pub enum InvokeFailure {
    Manager(ManagerError),
    Invoke(InvokeError),
}

#[cfg(test)]
mod archive_safety_tests {
    use super::*;

    #[test]
    fn write_package_archive_never_overwrites_or_loses_existing_bytes() {
        let dir = tempfile::tempdir().unwrap();
        let pkg_a = b"package-bytes-with-sig-a";
        let (path_a, created_a) = write_package_archive(dir.path(), "example.demo", pkg_a).unwrap();
        assert!(created_a);

        // Identical bytes after restart reuse existing path with created=false so
        // a later commit failure will never delete the live archive.
        let (path_a2, created_a2) = write_package_archive(dir.path(), "example.demo", pkg_a).unwrap();
        assert_eq!(path_a, path_a2);
        assert!(!created_a2);
        assert_eq!(std::fs::read(&path_a).unwrap(), pkg_a);

        // Different bytes (e.g. changed SIGNATURE or ui/*) get a distinct path.
        let pkg_b = b"package-bytes-with-sig-b";
        let (path_b, created_b) = write_package_archive(dir.path(), "example.demo", pkg_b).unwrap();
        assert!(created_b);
        assert_ne!(path_a, path_b);
        assert_eq!(std::fs::read(&path_a).unwrap(), pkg_a);
        assert_eq!(std::fs::read(&path_b).unwrap(), pkg_b);
    }

    #[test]
    fn restore_from_disk_backs_up_corrupt_registry() {
        let dir = tempfile::tempdir().unwrap();
        let reg = dir.path().join("registry.json");
        std::fs::write(&reg, b"{not valid json").unwrap();
        let mgr = PluginManager::new(dir.path().to_path_buf()).unwrap();
        assert!(mgr.list("en").is_empty());
        assert_eq!(
            std::fs::read(dir.path().join("registry.json.corrupt")).unwrap(),
            b"{not valid json"
        );
    }

    #[cfg(unix)]
    #[test]
    fn load_dev_dir_rejects_symlinks() {
        let dir = tempfile::tempdir().unwrap();
        let real = dir.path().join("real.json");
        std::fs::write(&real, b"{}").unwrap();
        std::os::unix::fs::symlink(&real, dir.path().join("manifest.json")).unwrap();
        let err = load_dev_dir(dir.path()).unwrap_err();
        assert!(matches!(err, PackageError::UnsafePath(_)));
    }

    /// A manager with `example.hooked`, registration 1, whose hooks are not yet
    /// asked for.
    fn hooked_manager(dir: &Path) -> PluginManager {
        let mgr = PluginManager::new(dir.to_path_buf()).unwrap();
        let manifest: Manifest = serde_json::from_value(serde_json::json!({
            "api": 2,
            "kind": "wasm",
            "publisher": "example",
            "name": "hooked",
            "version": "1.0.0",
            "title": { "en": "Hooked" },
            "glyph": "extension",
            "tone": "blue",
            "permissions": []
        }))
        .unwrap();
        let (tx, _) = watch::channel(false);
        let lazy = Arc::new(LazyBackend::deferred(
            mgr.engine.clone(),
            mgr.cache_dir(),
            PluginSource::DevDir { dir: dir.to_path_buf() },
            "example.hooked".into(),
            None,
            None,
            String::new(),
            String::new(),
            Vec::new(),
        ));
        {
            let mut st = mgr.state.lock().unwrap();
            st.plugins.insert(
                "example.hooked".into(),
                LivePlugin {
                    reg_id: 1,
                    manifest,
                    source: PluginSource::DevDir { dir: dir.to_path_buf() },
                    file_fingerprint: None,
                    signer: None,
                    publisher_key: None,
                    wasm_digest: String::new(),
                    content_digest: String::new(),
                    has_web_ui: false,
                    has_native_ui: false,
                    has_server_card: false,
                    has_probes: false,
                    has_hooks: true,
                    methods: Vec::new(),
                    enabled: true,
                    enable_epoch: 1,
                    breaker: Breaker::default(),
                    tripped: None,
                    withdrawn: false,
                    previous: None,
                    rolled_back_from: None,
                    approved_permissions: Vec::new(),
                    generation: 1,
                    backend: lazy,
                    probe_defs: None,
                    subscribed_hooks: None,
                    hook_retry_after: None,
                    hook_failures: 0,
                    scope_cancel: tx,
                },
            );
        }
        mgr
    }

    #[test]
    fn a_registration_or_generation_replaced_meanwhile_is_not_turned_off() {
        let dir = tempfile::tempdir().unwrap();
        let mgr = hooked_manager(dir.path());
        let why = Tripped { entry: ExportKind::Hook, fault: crate::breaker::FaultKind::Trap };
        let enabled = || mgr.state.lock().unwrap().plugins["example.hooked"].enabled;
        let id_of = |reg_id, generation, enable_epoch| CallIdentity { reg_id, generation, enable_epoch };
        mgr.switch("example.hooked", false, Off::Tripped(why), Some(id_of(0, 1, 1)), "en").unwrap();
        assert!(enabled());
        // Same registration after a reload (generation moved from 1 to 2).
        mgr.state.lock().unwrap().plugins.get_mut("example.hooked").unwrap().generation = 2;
        mgr.switch("example.hooked", false, Off::Tripped(why), Some(id_of(1, 1, 1)), "en").unwrap();
        assert!(enabled());
        // Stale generation outcomes neither accumulate nor trip the new generation.
        for _ in 0..crate::breaker::TRIP_AFTER {
            mgr.note_outcome(
                "example.hooked",
                id_of(1, 1, 1),
                ExportKind::Hook,
                Err(&InvokeError::Trap(String::new())),
            );
        }
        assert!(enabled());
        // Disable then re-enable: stale enable_epoch cannot trip the new enabled lifetime.
        let before_toggle = mgr.state.lock().unwrap().plugins["example.hooked"].call_identity();
        mgr.set_enabled("example.hooked", false, "en").unwrap();
        mgr.set_enabled("example.hooked", true, "en").unwrap();
        assert!(enabled());
        mgr.switch("example.hooked", false, Off::Tripped(why), Some(before_toggle), "en").unwrap();
        assert!(enabled());
        for _ in 0..crate::breaker::TRIP_AFTER {
            mgr.note_outcome(
                "example.hooked",
                before_toggle,
                ExportKind::Hook,
                Err(&InvokeError::Trap(String::new())),
            );
        }
        assert!(enabled());
        let current = mgr.state.lock().unwrap().plugins["example.hooked"].call_identity();
        mgr.switch("example.hooked", false, Off::Tripped(why), Some(current), "en").unwrap();
        assert!(!enabled());
        assert_eq!(mgr.state.lock().unwrap().plugins["example.hooked"].tripped, Some(why));
    }

    /// As it is started with a registry of before the withdrawal.
    #[test]
    fn a_registry_older_than_the_list_brings_nothing_withdrawn_back() {
        let dir = tempfile::tempdir().unwrap();
        let mgr = hooked_manager(dir.path());
        let kept = dir.path().join("packages/old.fsba");
        std::fs::write(&kept, b"old").unwrap();
        {
            let mut st = mgr.state.lock().unwrap();
            let p = st.plugins.get_mut("example.hooked").unwrap();
            p.source = PluginSource::Installed { file: dir.path().join("packages/now.fsba") };
            p.previous = Some(PreviousPackage {
                version: "0.9.0".into(),
                file: kept.clone(),
                approved_permissions: vec![],
                signer: None,
                publisher_key: None,
                content_digest: "deadbeef".into(),
                wasm_digest: "cafebabe".into(),
            });
        }
        *mgr.revocations.lock().unwrap() = (
            Revocations::unsigned(1, serde_json::json!([{ "id": "example.hooked", "reason": "Leaks keys" }])),
            true,
        );

        assert_eq!(mgr.hold_to_revocations().unwrap(), ["example.hooked"]);
        let disk: RegistryDisk = serde_json::from_slice(&std::fs::read(mgr.registry_path()).unwrap()).unwrap();
        let rec = &disk.plugins[0];
        assert!(!rec.enabled && rec.withdrawn && rec.previous.is_none());
        let st = mgr.state.lock().unwrap();
        let p = &st.plugins["example.hooked"];
        assert!(!p.enabled && p.withdrawn && p.previous.is_none());
        assert!(!kept.exists());
    }

    #[test]
    fn tripped_then_revoked_plugin_becomes_withdrawn_and_blocks_approval_and_previous_drop_notifies() {
        let dir = tempfile::tempdir().unwrap();
        let mgr = hooked_manager(dir.path());
        let kept = dir.path().join("packages/old.fsba");
        std::fs::write(&kept, b"old").unwrap();
        let mut rx = mgr.subscribe();
        {
            let mut st = mgr.state.lock().unwrap();
            let p = st.plugins.get_mut("example.hooked").unwrap();
            p.source = PluginSource::Installed { file: dir.path().join("packages/now.fsba") };
            p.previous = Some(PreviousPackage {
                version: "0.9.0".into(),
                file: kept.clone(),
                approved_permissions: vec![],
                signer: None,
                publisher_key: None,
                content_digest: "deadbeef".into(),
                wasm_digest: "cafebabe".into(),
            });
        }
        // Revoking only the previous archive drops it and emits a refresh event.
        mgr.set_revocations(Revocations::unsigned(
            1,
            serde_json::json!([{ "id": "example.hooked", "versions": ["0.9.0"], "reason": "Bad old" }]),
        ))
        .unwrap();
        assert!(!kept.exists());
        assert!(matches!(
            rx.try_recv(),
            Ok(PluginEvent::Toggled { id, enabled: true }) if id == "example.hooked"
        ));

        // Trip the current version, then revoke it: tripped must convert to withdrawn,
        // and permission approval must be refused.
        let why = Tripped { entry: ExportKind::Hook, fault: crate::breaker::FaultKind::Trap };
        let id = mgr.state.lock().unwrap().plugins["example.hooked"].call_identity();
        mgr.switch("example.hooked", false, Off::Tripped(why), Some(id), "en").unwrap();
        let _ = rx.try_recv();
        mgr.set_revocations(Revocations::unsigned(
            2,
            serde_json::json!([{ "id": "example.hooked", "versions": ["1.0.0"], "reason": "Leaks" }]),
        ))
        .unwrap();
        {
            let st = mgr.state.lock().unwrap();
            let p = &st.plugins["example.hooked"];
            assert!(!p.enabled && p.tripped.is_none() && p.withdrawn);
        }
        assert!(matches!(
            mgr.approve_permissions("example.hooked", "en"),
            Err(ManagerError::Revoked { .. })
        ));
    }

    #[test]
    fn set_revocations_retries_persistence_for_same_unpersisted_list() {
        let dir = tempfile::tempdir().unwrap();
        let mgr = hooked_manager(dir.path());
        // Block persistence by placing a directory at revoked.json.
        let revoked_path = mgr.revocations_path();
        std::fs::create_dir_all(&revoked_path).unwrap();
        let list = Revocations::unsigned(
            1,
            serde_json::json!([{ "id": "other.app", "versions": ["1.0.0"], "reason": "Bad" }]),
        );
        assert!(mgr.set_revocations(list.clone()).is_err());

        // Clear the obstruction and submit the exact same list again: it must persist now.
        std::fs::remove_dir_all(&revoked_path).unwrap();
        mgr.set_revocations(list).unwrap();
        assert!(revoked_path.is_file());
    }

    #[test]
    fn automatic_trip_still_halts_plugin_when_registry_write_fails() {
        let dir = tempfile::tempdir().unwrap();
        let mgr = hooked_manager(dir.path());
        // Replace registry.json with a directory so atomic rename fails.
        std::fs::create_dir_all(dir.path().join("registry.json")).unwrap();
        let why = Tripped { entry: ExportKind::Hook, fault: crate::breaker::FaultKind::Timeout };
        let id = mgr.state.lock().unwrap().plugins["example.hooked"].call_identity();
        let err = mgr.switch("example.hooked", false, Off::Tripped(why), Some(id), "en");
        assert!(err.is_err());
        let st = mgr.state.lock().unwrap();
        let p = &st.plugins["example.hooked"];
        assert!(!p.enabled);
        assert_eq!(p.tripped, Some(why));
    }

    /// On more than one thread, where the change is written off the worker.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_plugin_that_cannot_say_what_it_subscribes_to_is_turned_off() {
        let dir = tempfile::tempdir().unwrap();
        let mgr = hooked_manager(dir.path());
        let id = mgr.state.lock().unwrap().plugins["example.hooked"].call_identity();
        for _ in 0..crate::breaker::TRIP_AFTER {
            assert!(mgr.state.lock().unwrap().plugins["example.hooked"].enabled);
            mgr.note_hook_discovery("example.hooked", id, Some(Err(InvokeError::DeadlineExceeded)));
        }
        let tripped = mgr.state.lock().unwrap().plugins["example.hooked"].tripped;
        assert_eq!(tripped, Some(Tripped { entry: ExportKind::Hook, fault: crate::breaker::FaultKind::Timeout }));
    }

    #[test]
    fn hook_discovery_failure_applies_exponential_backoff_and_resets() {
        let dir = tempfile::tempdir().unwrap();
        let mgr = hooked_manager(dir.path());
        let id = mgr.state.lock().unwrap().plugins["example.hooked"].call_identity();

        let t0 = Instant::now();
        mgr.record_hook_discovery_failure("example.hooked", id, t0);
        {
            let st = mgr.state.lock().unwrap();
            let p = st.plugins.get("example.hooked").unwrap();
            assert_eq!(p.hook_failures, 1);
            assert_eq!(p.hook_retry_after, Some(t0 + discovery_backoff(1)));
        }

        mgr.record_hook_discovery_failure("example.hooked", id, t0);
        {
            let st = mgr.state.lock().unwrap();
            let p = st.plugins.get("example.hooked").unwrap();
            assert_eq!(p.hook_failures, 2);
            assert_eq!(p.hook_retry_after, Some(t0 + discovery_backoff(2)));
        }

        // Stale enable_epoch from before a switch must not bump failure backoff.
        let stale = CallIdentity { enable_epoch: id.enable_epoch + 1, ..id };
        mgr.record_hook_discovery_failure("example.hooked", stale, t0);
        assert_eq!(mgr.state.lock().unwrap().plugins["example.hooked"].hook_failures, 2);

        mgr.cache_discovered_hooks("example.hooked", id.reg_id, id.generation, Vec::new());
        let st = mgr.state.lock().unwrap();
        let p = st.plugins.get("example.hooked").unwrap();
        assert_eq!(p.hook_failures, 0);
        assert_eq!(p.hook_retry_after, None);
        assert_eq!(p.subscribed_hooks, Some(Vec::new()));
    }

    #[test]
    fn filter_retained_permissions_drops_exec_argv_on_allowlist_widening() {
        let declared = vec!["exec-argv".to_string(), "status".to_string()];
        let prev_approved = vec!["exec-argv".to_string(), "status".to_string(), "status".to_string()];
        let prev_allow = vec!["uname".to_string(), "df".to_string()];

        // Unchanged or shrunk allowlist preserves `exec-argv`.
        let kept_same = filter_retained_permissions(
            prev_approved.clone(),
            &declared,
            Some(&prev_allow),
            &["df".to_string()],
            Some(&[]),
            &[],
        );
        assert_eq!(kept_same, vec!["exec-argv", "status"]);

        // Fresh pre-approval (prev_exec_allow == None) keeps `exec-argv`.
        let kept_fresh = filter_retained_permissions(
            prev_approved.clone(),
            &declared,
            None,
            &["uname".to_string(), "lsblk".to_string()],
            None,
            &[],
        );
        assert_eq!(kept_fresh, vec!["exec-argv", "status"]);

        // Widening drops `exec-argv` so the user must review and re-approve.
        let dropped = filter_retained_permissions(
            prev_approved,
            &declared,
            Some(&prev_allow),
            &["uname".to_string(), "lsblk".to_string()],
            Some(&[]),
            &[],
        );
        assert_eq!(dropped, vec!["status"]);

        // Widening `httpAllow` (e.g. adding `loopback`) revokes `network`.
        let net_declared = vec!["network".to_string(), "status".to_string()];
        let net_dropped = filter_retained_permissions(
            net_declared.clone(),
            &net_declared,
            Some(&[]),
            &[],
            Some(&[]),
            &["loopback".to_string()],
        );
        assert_eq!(net_dropped, vec!["status"]);
        assert_eq!(CACHED_META_SCHEMA_VERSION, 8);
    }

    #[test]
    fn restore_from_disk_does_not_defer_unknown_cached_signer() {
        let tmp = tempfile::tempdir().unwrap();
        let pkg_path = tmp.path().join("packages").join("serverbox.stale.fsba");
        std::fs::create_dir_all(pkg_path.parent().unwrap()).unwrap();
        std::fs::write(&pkg_path, b"not-a-valid-fsba").unwrap();
        let (file_len, file_mtime_ns) = file_fingerprint(&pkg_path).unwrap();

        let manifest: Manifest = serde_json::from_value(serde_json::json!({
            "api": 2,
            "publisher": "serverbox",
            "name": "stale",
            "version": "0.2.2",
            "kind": "wasm",
            "hosts": ["app"],
            "title": "Stale",
            "glyph": "extension",
            "tone": "sky",
            "permissions": ["status"],
        }))
        .unwrap();
        let record = RegistryRecord {
            id: "serverbox.stale".into(),
            source: PluginSource::Installed { file: pkg_path },
            enabled: true,
            tripped: None,
            withdrawn: false,
            previous: None,
            rolled_back_from: None,
            approved_permissions: vec!["status".into()],
            signer: Some("unknown-legacy-key".into()),
            publisher_key: None,
            cached_meta: Some(CachedPluginMeta {
                schema_version: CACHED_META_SCHEMA_VERSION,
                runtime_abi: CACHED_META_RUNTIME_ABI.into(),
                file_len: Some(file_len),
                file_mtime_ns: Some(file_mtime_ns),
                manifest,
                wasm_digest: "a".repeat(64),
                content_digest: "b".repeat(64),
                has_web_ui: false,
                has_native_ui: true,
                has_server_card: false,
                has_probes: false,
                has_hooks: false,
                methods: Vec::new(),
            }),
        };
        let registry_bytes = serde_json::to_vec_pretty(&RegistryDisk {
            plugins: vec![record],
        })
        .unwrap();
        std::fs::write(tmp.path().join("registry.json"), registry_bytes).unwrap();

        let mgr = PluginManager::new(tmp.path().to_path_buf()).unwrap();
        assert!(mgr.list("en").is_empty(), "stale-signer cached record must not be deferred into live plugins");
        assert!(mgr.has_known_id("serverbox.stale"), "failed eager restore should preserve record as unresolved");
    }

    #[test]
    fn restore_from_disk_keeps_retired_first_party_key_unresolved_for_migration() {
        let tmp = tempfile::tempdir().unwrap();
        let pkg_path = tmp.path().join("packages").join("serverbox.legacy.fsba");
        std::fs::create_dir_all(pkg_path.parent().unwrap()).unwrap();
        std::fs::write(&pkg_path, b"not-a-valid-fsba").unwrap();
        let (file_len, file_mtime_ns) = file_fingerprint(&pkg_path).unwrap();

        let manifest: Manifest = serde_json::from_value(serde_json::json!({
            "api": 2,
            "publisher": "serverbox",
            "name": "legacy",
            "version": "0.2.2",
            "kind": "wasm",
            "hosts": ["app"],
            "title": "Legacy",
            "glyph": "extension",
            "tone": "sky",
            "permissions": ["status"],
        }))
        .unwrap();
        let record = RegistryRecord {
            id: "serverbox.legacy".into(),
            source: PluginSource::Installed { file: pkg_path },
            enabled: true,
            tripped: None,
            withdrawn: false,
            previous: None,
            rolled_back_from: None,
            approved_permissions: vec!["status".into()],
            signer: Some("serverbox-2026".into()),
            publisher_key: None,
            cached_meta: Some(CachedPluginMeta {
                schema_version: CACHED_META_SCHEMA_VERSION,
                runtime_abi: CACHED_META_RUNTIME_ABI.into(),
                file_len: Some(file_len),
                file_mtime_ns: Some(file_mtime_ns),
                manifest: manifest.clone(),
                wasm_digest: "a".repeat(64),
                content_digest: "b".repeat(64),
                has_web_ui: false,
                has_native_ui: true,
                has_server_card: false,
                has_probes: false,
                has_hooks: false,
                methods: Vec::new(),
            }),
        };
        let registry_bytes = serde_json::to_vec_pretty(&RegistryDisk {
            plugins: vec![record],
        })
        .unwrap();
        std::fs::write(tmp.path().join("registry.json"), registry_bytes).unwrap();

        let mgr = PluginManager::new(tmp.path().to_path_buf()).unwrap();
        assert!(
            mgr.list("en").is_empty(),
            "retired-key cached record must not be deferred into live plugins"
        );
        assert!(
            mgr.has_known_id("serverbox.legacy"),
            "retired-key record must remain unresolved for seamless migration"
        );

        let st = mgr.state.lock().unwrap();
        let unresolved = st.unresolved.get("serverbox.legacy").unwrap();
        assert!(
            unresolved.signer_verified,
            "retired first-party unresolved record keeps signer_verified=true so permissions survive migration"
        );

        let make_pkg = |signer: Option<&str>| LoadedPackage {
            manifest: manifest.clone(),
            wasm_bytes: Vec::new(),
            wasm_digest: "c".repeat(64),
            content_digest: "d".repeat(64),
            signer: signer.map(str::to_string),
            publisher_key: None,
            icon_bytes: None,
            icon_mime: None,
            has_web_ui: false,
        };
        assert!(
            PluginManager::check_publisher_replacement(
                &st,
                &make_pkg(Some("serverbox-plugin-mldsa87-2026")),
                false,
            )
            .is_ok(),
            "active ML-DSA-87 key must be allowed to replace retired unresolved record"
        );
        assert!(matches!(
            PluginManager::check_publisher_replacement(&st, &make_pkg(None), false),
            Err(ManagerError::PublisherChanged)
        ));
        assert!(matches!(
            PluginManager::check_publisher_replacement(&st, &make_pkg(Some("other-key")), false),
            Err(ManagerError::PublisherChanged)
        ));
        assert!(matches!(
            PluginManager::check_publisher_replacement(&st, &make_pkg(Some("serverbox-2026")), false),
            Err(ManagerError::PublisherChanged)
        ));
    }
}
