//! Desk apps' backends run by the agent (`docs/src/content/docs/development/desk-app-reference.md`): the
//! compiled components by package, and each app's job.

pub mod agent;
pub mod background;
pub mod catalog;
pub mod guards;
pub mod hooks;
pub mod probes;
pub mod runtime;
pub mod settings;
pub mod store;
pub use sbm_app_runtime::{sign, value};

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use sbm_app_runtime::breaker::{Breaker, Tripped};
use sbm_app_runtime::profile::Usage;
use sbm_app_runtime::revocation::Revocations;
use sbm_app_runtime::runtime::{ExportKind, InvokeError};
use serde::Serialize;
use serde_json::Value;
use tokio::sync::{Semaphore, watch};

use crate::stacks::job::{Job, JobSlot, JobView};
use crate::utils::lock::LockExt;
use runtime::{Backend, LoadError};

/// Calls running at once, across apps: each holds an instance (up to
/// `runtime::MAX_MEMORY`) until it ends.
const MAX_CALLS: usize = 8;
/// Jobs running at once, across apps (one per app): each holds an instance
/// for as long as it runs, so apart from the calls'.
const MAX_JOBS: usize = 4;
/// Background watches/scheduled tasks running at once across apps.
const MAX_BACKGROUND_RUNS: usize = 4;
/// Apps told of a lifecycle event at once: each holds an instance, so apart
/// from the calls'. One more waits its turn.
const MAX_HOOK_RUNS: usize = 4;
/// Total concurrent guard invocations across all apps.
const MAX_GUARD_RUNS: usize = 16;
/// Per-app concurrency cap for guards so one stuck fail-closed guard cannot
/// monopolize `guard_slots` and starve unrelated apps/actions.
const MAX_GUARDS_PER_APP: usize = 2;

/// This agent, for `minHostVersion` and `maxHostVersion`.
pub fn host() -> sbm_app_runtime::package::Host {
    use sbm_app_runtime::package::HostVersion;
    static VERSION: std::sync::LazyLock<HostVersion> =
        std::sync::LazyLock::new(|| HostVersion::of_host(env!("CARGO_PKG_VERSION")).expect("a semver version"));
    sbm_app_runtime::package::Host { name: "monitor", version: *VERSION }
}

/// How a job ended, beside its lines: the function's value or its error.
#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Outcome {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<Refusal>,
}

/// An app's own error or the host's, as the frame gets it.
#[derive(Clone, Serialize)]
pub struct Refusal {
    pub error: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub message: String,
}

/// An app's job: the job (lines, state, cancel), the function it runs,
/// whether the plugin itself emitted output, and how it ended.
pub struct AppJob {
    pub job: Arc<Job>,
    pub function: String,
    pub has_output: AtomicBool,
    pub outcome: Mutex<Option<Outcome>>,
}

/// An app's job as the frame reads it: the job's lines and state, its
/// function, and how it ended (`error` the app's or the host's refusal, one
/// key, never the job's own text beside it).
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AppJobView {
    pub id: u64,
    pub kind: crate::stacks::job::JobKind,
    pub state: crate::stacks::job::JobState,
    pub lines: Vec<crate::stacks::job::Line>,
    pub next: u64,
    pub function: String,
    #[serde(default, rename = "hasOutput")]
    pub has_output: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<Refusal>,
}

impl AppJob {
    /// Appends a line emitted by the plugin itself or its commands (distinct
    /// from synthetic host status/error lines pushed directly onto `self.job`).
    pub fn record_output(&self, text: impl Into<String>) {
        self.has_output.store(true, Ordering::Relaxed);
        self.job.push(text);
    }

    pub fn view(&self, since: u64) -> AppJobView {
        let JobView { id, kind, state, error, lines, next } = self.job.view(since);
        let Outcome { value, error: refusal } = self.outcome.locked().clone().unwrap_or(Outcome { value: None, error: None });
        // Ended with no outcome of the app's (the host's own failure): the
        // job's words.
        let error = refusal.or_else(|| error.map(|e| Refusal { error: e, message: String::new() }));
        AppJobView {
            id,
            kind,
            state,
            lines,
            next,
            function: self.function.clone(),
            has_output: self.has_output.load(Ordering::Relaxed),
            value,
            error,
        }
    }
}

/// Why starting a new app job was refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BeginError {
    /// The app was removed or replaced since its lifecycle epoch was captured.
    StaleEpoch,
    /// Another job for this app is still running.
    Busy,
}

fn begin_locked(jobs: &mut HashMap<String, Slot>, app: &str, function: &str) -> Option<Arc<AppJob>> {
    let entry = jobs.entry(app.to_string()).or_default();
    let job = entry.slot.begin(crate::stacks::job::JobKind::App)?;
    let app_job = Arc::new(AppJob {
        job,
        function: function.to_string(),
        has_output: AtomicBool::new(false),
        outcome: Mutex::new(None),
    });
    entry.last = Some(app_job.clone());
    Some(app_job)
}

/// One app's job slot and the job it holds, with its function and outcome.
#[derive(Default)]
struct Slot {
    slot: JobSlot,
    last: Option<Arc<AppJob>>,
}

/// Monotonic lifecycle epoch tracker combining a global generation (bumped on
/// account-wide invalidation like password change) with per-app epochs (bumped
/// on install/upgrade/remove/approval), so apps never previously written into
/// `per_app` still advance their epoch on `end_all_jobs`.
#[derive(Default)]
struct EpochState {
    global: u64,
    per_app: HashMap<String, u64>,
}

impl EpochState {
    fn current(&self, app_id: &str) -> u64 {
        self.global
            .wrapping_add(self.per_app.get(app_id).copied().unwrap_or(0))
    }

    fn bump_app(&mut self, app_id: &str) {
        let entry = self.per_app.entry(app_id.to_string()).or_insert(0);
        *entry = entry.wrapping_add(1);
    }

    fn bump_all(&mut self) {
        self.global = self.global.wrapping_add(1);
    }
}

/// The folder of an agent whose database is in memory: it is of no use to the
/// next one, and goes with this. The tests start thousands.
struct Scratch(PathBuf);

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

type BackendLoadOutcome = Result<Arc<Backend>, LoadError>;

/// Shared compilation cell for one component digest: a caller timing out while
/// waiting does not cancel or discard the single background Wasmtime compile.
#[derive(Default)]
struct BackendCell {
    loaded: OnceLock<Arc<Backend>>,
    inflight: Mutex<Option<watch::Receiver<Option<BackendLoadOutcome>>>>,
}

impl BackendCell {
    fn get(&self) -> Option<&Arc<Backend>> {
        self.loaded.get()
    }
}

pub struct Apps {
    /// `<database dir>/apps/cache`: compiled components (a protected tree).
    cache: PathBuf,
    /// `<database dir>/apps/data/<app id>`: each app's own folder.
    data: PathBuf,
    /// One cell per `(app_id, wasm_sha256)`, isolating per-app usage profiles
    /// and resident Wasmtime stores while sharing the on-disk `.cwasm` cache.
    backends: Mutex<HashMap<(String, String), Arc<BackendCell>>>,
    jobs: Mutex<HashMap<String, Slot>>,
    pub calls: Arc<Semaphore>,
    pub job_slots: Arc<Semaphore>,
    /// Concurrency cap for background watches and scheduled maintenance tasks.
    pub background_slots: Arc<Semaphore>,
    /// Shared per-host metric data plane (`sbm:app/metrics`).
    pub metrics: Arc<sbm_app_runtime::metrics::MetricStore>,
    /// Isolated per-plugin SQLite stores (`apps/stores/<app_id>/store.db`).
    pub stores: Arc<store::PluginStoreManager>,
    /// Unified probe scheduler for approved wasm apps.
    pub probe_scheduler: Mutex<sbm_app_runtime::probes::ProbeScheduler>,
    /// Validated `probes.spec()` cache keyed by component `sha256`.
    pub probe_specs: Mutex<HashMap<String, Vec<sbm_app_runtime::probes::ProbeDef>>>,
    /// Validated `background.spec()` cache keyed by component `sha256`.
    pub background_specs: Mutex<HashMap<String, sbm_app_runtime::background::BackgroundSpec>>,
    /// Last execution timestamp per `(app_id, watch_id)` for interval pacing.
    pub watch_last_run: Mutex<HashMap<(String, String), Instant>>,
    /// In-flight guard preventing overlapping executions of the same watch or task.
    pub background_in_flight: Mutex<HashSet<(String, String)>>,
    /// What each app was told through `sbm:app/hooks`.
    pub hooks: Mutex<hooks::Hooks>,
    /// Concurrency cap for lifecycle hooks.
    pub hook_slots: Arc<Semaphore>,
    /// Concurrency cap for guards, apart from the hooks': an action waits for them.
    pub guard_slots: Arc<Semaphore>,
    /// Per-app guard concurrency semaphores preventing a single slow/hung guard
    /// app from starving `guard_slots` globally.
    guard_per_app: Mutex<HashMap<String, Arc<Semaphore>>>,
    /// Each app's faults in a row, and why it is stopped once it is. In memory:
    /// a restarted agent gives it another try.
    breakers: Mutex<HashMap<String, (Breaker, Option<Tripped>)>>,
    /// The packages ServerBox withdrew, kept in `<apps>/revoked.json`, paired
    /// with whether the active list has been persisted.
    revocations: Mutex<(Revocations, bool)>,
    /// Which installed apps that means, and why (a text, or one by locale).
    revoked: Mutex<HashMap<String, Value>>,
    /// One look over the installed apps at a time (`api::apps::check_revoked`).
    pub revoking: tokio::sync::Mutex<()>,
    /// Sliding-window rate limiter for `sbm:monitor/notify`.
    pub notice_limiter: Mutex<sbm_app_runtime::background::NoticeRateLimiter>,
    /// Per-app & global monotonic epochs bumped on install/upgrade/remove/approval
    /// and account invalidation so in-flight probe/background/job runs never
    /// commit orphan state.
    probe_app_epochs: Mutex<EpochState>,
    /// Per-app cancellation signal sent when an app is removed, replaced, or
    /// re-approved so in-flight background watches/tasks stop immediately,
    /// tagged with the lifecycle epoch it belongs to.
    background_cancels: Mutex<HashMap<String, (u64, tokio::sync::watch::Sender<bool>)>>,
    /// Guards the background probe worker so monitoring ticks never overlap
    /// or block core telemetry collection.
    pub probe_running: Arc<AtomicBool>,
    /// Serializes per-app `data/` directory creation (checked against
    /// `probe_app_epochs`) with `forget_data` removal.
    data_io_lock: Mutex<()>,
    /// One pass over the shipped apps at a time (`api::apps::keep_first_party`).
    pub first_party: tokio::sync::Mutex<()>,
    /// Per-app async lock serializing `DELETE /api/v1/apps/{id}` so concurrent
    /// removals cannot double-fire `PluginDisabling` or delete the app while an
    /// earlier request is still running its last-call hook.
    removing: Mutex<HashMap<String, Arc<tokio::sync::Mutex<()>>>>,
    /// Per-app cancellation tokens for in-flight agent commands so revoking
    /// agent consent (`PUT /apps/{id}/agent`) or replacing/halting an app
    /// stops running agent calls immediately without disrupting probes/jobs.
    agent_cancels: Mutex<HashMap<String, Vec<(u64, fl_pi_llm::host::Cancel)>>>,
    next_agent_cancel: AtomicU64,
    /// Dropped last so SQLite stores and wasm caches release all file handles
    /// before removing the temporary test directory (critical on Windows).
    _scratch: Option<Scratch>,
}

/// RAII registration of an in-flight agent command's cancellation token.
pub struct AgentCancelGuard {
    apps: Arc<Apps>,
    app_id: String,
    id: u64,
    cancel: fl_pi_llm::host::Cancel,
    forwarder: Option<tokio::task::JoinHandle<()>>,
}

impl AgentCancelGuard {
    pub fn cancel(&self) -> fl_pi_llm::host::Cancel {
        self.cancel.clone()
    }
}

impl Drop for AgentCancelGuard {
    fn drop(&mut self) {
        if let Some(handle) = self.forwarder.take() {
            handle.abort();
        }
        let mut map = self.apps.agent_cancels.locked();
        if let Some(list) = map.get_mut(&self.app_id) {
            list.retain(|(entry_id, _)| *entry_id != self.id);
            if list.is_empty() {
                map.remove(&self.app_id);
            }
        }
    }
}

/// RAII guard holding a per-app removal lock and pruning the map entry once idle.
pub struct RemovingGuard {
    apps: Arc<Apps>,
    app_id: String,
    _guard: Option<tokio::sync::OwnedMutexGuard<()>>,
}

impl Drop for RemovingGuard {
    fn drop(&mut self) {
        self._guard.take();
        let mut map = self.apps.removing.locked();
        if map.get(&self.app_id).is_some_and(|m| Arc::strong_count(m) == 1) {
            map.remove(&self.app_id);
        }
    }
}

impl Apps {
    pub fn dir_beside(db: &Path) -> PathBuf {
        db.parent().unwrap_or_else(|| Path::new(".")).join("apps")
    }

    pub fn new(db_file: Option<&Path>) -> Self {
        let dir = match db_file {
            Some(f) => std::path::absolute(Self::dir_beside(f)).unwrap_or_else(|_| Self::dir_beside(f)),
            None => {
                static NEXT_EPHEMERAL_DIR: AtomicU64 = AtomicU64::new(0);
                let seq = NEXT_EPHEMERAL_DIR.fetch_add(1, Ordering::Relaxed);
                std::env::temp_dir().join(format!("sbm-apps-{}-{seq}", std::process::id()))
            }
        };
        Self {
            _scratch: db_file.is_none().then(|| Scratch(dir.clone())),
            cache: dir.join("cache"),
            data: dir.join("data"),
            backends: Mutex::default(),
            jobs: Mutex::default(),
            calls: Arc::new(Semaphore::new(MAX_CALLS)),
            job_slots: Arc::new(Semaphore::new(MAX_JOBS)),
            background_slots: Arc::new(Semaphore::new(MAX_BACKGROUND_RUNS)),
            metrics: Arc::new(sbm_app_runtime::metrics::MetricStore::new()),
            stores: Arc::new(store::PluginStoreManager::new(dir.join("stores"))),
            probe_scheduler: Mutex::new(sbm_app_runtime::probes::ProbeScheduler::new()),
            probe_specs: Mutex::default(),
            background_specs: Mutex::default(),
            watch_last_run: Mutex::default(),
            background_in_flight: Mutex::default(),
            hooks: Mutex::default(),
            breakers: Mutex::default(),
            revocations: Mutex::new((
                match std::fs::read_to_string(dir.join("revoked.json")) {
                    Ok(raw) => match Revocations::read(&raw) {
                        Ok(list) => list,
                        Err(e) => {
                            tracing::warn!("ignoring invalid revoked.json: {e}");
                            Revocations::default()
                        }
                    },
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => Revocations::default(),
                    Err(e) => {
                        tracing::warn!("failed to read revoked.json: {e}");
                        Revocations::default()
                    }
                },
                true,
            )),
            revoked: Mutex::default(),
            revoking: tokio::sync::Mutex::new(()),
            hook_slots: Arc::new(Semaphore::new(MAX_HOOK_RUNS)),
            guard_slots: Arc::new(Semaphore::new(MAX_GUARD_RUNS)),
            guard_per_app: Mutex::default(),
            notice_limiter: Mutex::default(),
            probe_app_epochs: Mutex::default(),
            background_cancels: Mutex::default(),
            probe_running: Arc::new(AtomicBool::new(false)),
            data_io_lock: Mutex::default(),
            first_party: tokio::sync::Mutex::const_new(()),
            removing: Mutex::default(),
            agent_cancels: Mutex::default(),
            next_agent_cancel: AtomicU64::new(1),
        }
    }

    /// Registers an in-flight agent command cancellation token for [app_id],
    /// forwarding any caller-provided [outer] cancel into it.
    pub fn register_agent_cancel(
        self: &Arc<Self>,
        app_id: &str,
        outer: Option<fl_pi_llm::host::Cancel>,
    ) -> AgentCancelGuard {
        let cancel = fl_pi_llm::host::Cancel::new();
        let id = self.next_agent_cancel.fetch_add(1, Ordering::Relaxed);
        self.agent_cancels.locked().entry(app_id.to_string()).or_default().push((id, cancel.clone()));
        let forwarder = outer.and_then(|outer| {
            if outer.is_cancelled() {
                cancel.cancel();
                None
            } else {
                let inner = cancel.clone();
                Some(tokio::spawn(async move {
                    outer.cancelled().await;
                    inner.cancel();
                }))
            }
        });
        AgentCancelGuard { apps: self.clone(), app_id: app_id.to_string(), id, cancel, forwarder }
    }

    /// Returns the per-app guard concurrency semaphore for [app_id] only if
    /// its lifecycle epoch still equals [expected_epoch], avoiding orphan map
    /// entries when an app was removed or replaced concurrently.
    pub fn guard_app_semaphore_if_epoch(&self, app_id: &str, expected_epoch: u64) -> Option<Arc<Semaphore>> {
        let mut map = self.guard_per_app.locked();
        if self.probe_app_epoch(app_id) != expected_epoch {
            return None;
        }
        Some(
            map.entry(app_id.to_string())
                .or_insert_with(|| Arc::new(Semaphore::new(MAX_GUARDS_PER_APP)))
                .clone(),
        )
    }

    /// Cancels all in-flight agent commands for [app_id].
    pub fn cancel_agent_commands(&self, app_id: &str) {
        let tokens: Vec<fl_pi_llm::host::Cancel> = {
            let map = self.agent_cancels.locked();
            map.get(app_id).map(|v| v.iter().map(|(_, c)| c.clone()).collect()).unwrap_or_default()
        };
        for token in tokens {
            token.cancel();
        }
    }

    /// Cancels all in-flight agent commands across every app.
    pub fn cancel_all_agent_commands(&self) {
        let tokens: Vec<fl_pi_llm::host::Cancel> = {
            let map = self.agent_cancels.locked();
            map.values().flat_map(|v| v.iter().map(|(_, c)| c.clone())).collect()
        };
        for token in tokens {
            token.cancel();
        }
    }

    /// The backend for [app_id] whose component's digest is [sha256], compiled
    /// from [bytes] (read only when it is not loaded yet) off the executor.
    /// Compilation runs in a detached task so one caller's timeout never
    /// discards a shared in-flight compile or triggers duplicate compile storms.
    pub async fn backend(
        &self,
        app_id: &str,
        sha256: &str,
        bytes: impl FnOnce() -> Option<Vec<u8>> + Send + 'static,
    ) -> Result<Arc<Backend>, LoadError> {
        self.backend_inner(app_id, sha256, None, bytes).await
    }

    /// Like [`Self::backend`], refusing to insert or retain a backend cell if
    /// [app_id]'s lifecycle epoch no longer equals [expected_epoch], so a
    /// concurrent uninstall/replacement cannot resurrect an orphan cell.
    pub async fn backend_if_epoch(
        &self,
        app_id: &str,
        sha256: &str,
        expected_epoch: u64,
        bytes: impl FnOnce() -> Option<Vec<u8>> + Send + 'static,
    ) -> Result<Arc<Backend>, LoadError> {
        self.backend_inner(app_id, sha256, Some(expected_epoch), bytes).await
    }

    async fn backend_inner(
        &self,
        app_id: &str,
        sha256: &str,
        expected_epoch: Option<u64>,
        bytes: impl FnOnce() -> Option<Vec<u8>> + Send + 'static,
    ) -> Result<Arc<Backend>, LoadError> {
        let key = (app_id.to_string(), sha256.to_string());
        let cell = {
            let mut backends = self.backends.locked();
            if expected_epoch.is_some_and(|exp| self.probe_app_epoch(app_id) != exp) {
                return Err(LoadError::Invalid("stale".into()));
            }
            backends.entry(key.clone()).or_default().clone()
        };
        if let Some(loaded) = cell.get() {
            return Ok(loaded.clone());
        }
        let mut rx = {
            let mut inflight = cell.inflight.locked();
            if let Some(loaded) = cell.get() {
                return Ok(loaded.clone());
            }
            if let Some(existing) = inflight.as_ref() {
                existing.clone()
            } else {
                let (tx, rx) = watch::channel(None);
                *inflight = Some(rx.clone());
                let (sha, cache, cell_bg) = (sha256.to_string(), self.cache.clone(), cell.clone());
                tokio::spawn(async move {
                    let loaded = tokio::task::spawn_blocking(move || {
                        let bytes = bytes().ok_or_else(|| LoadError::Invalid("missing".into()))?;
                        Backend::load(&bytes, &sha, &cache)
                    })
                    .await
                    .map_err(|e| LoadError::Invalid(e.to_string()))
                    .and_then(|res| res)
                    .map(Arc::new);
                    if let Ok(ref backend) = loaded {
                        let _ = cell_bg.loaded.set(backend.clone());
                    }
                    *cell_bg.inflight.locked() = None;
                    let _ = tx.send(Some(loaded));
                });
                rx
            }
        };
        let result = match rx.wait_for(|v| v.is_some()).await {
            Ok(guard) => guard.clone().expect("wait_for matched Some"),
            Err(_) => cell
                .get()
                .cloned()
                .ok_or_else(|| LoadError::Invalid("backend loader dropped".into())),
        };
        if expected_epoch.is_some_and(|exp| self.probe_app_epoch(app_id) != exp) {
            let removed = {
                let mut backends = self.backends.locked();
                if backends.get(&key).is_some_and(|cur| Arc::ptr_eq(cur, &cell)) {
                    backends.remove(&key)
                } else {
                    None
                }
            };
            if let Some(stale_cell) = removed
                && let Some(backend) = stale_cell.get()
            {
                backend.trim_idle(Duration::ZERO);
            }
            return Err(LoadError::Invalid("stale".into()));
        }
        if result.is_err() {
            let mut backends = self.backends.locked();
            if backends.get(&key).is_some_and(|cur| {
                Arc::ptr_eq(cur, &cell)
                    && cur.get().is_none()
                    && cur.inflight.locked().is_none()
                    && Arc::strong_count(cur) == 2
            }) {
                backends.remove(&key);
            }
        }
        result
    }

    /// Drops resident backend cell(s) owned by [app_id] (optionally matching
    /// [sha256]), trimming idle stores without removing the shared on-disk
    /// `.cwasm` cache.
    pub fn forget_app_backend(&self, app_id: &str, sha256: Option<&str>) {
        let removed: Vec<Arc<BackendCell>> = {
            let mut map = self.backends.locked();
            let keys: Vec<(String, String)> = map
                .keys()
                .filter(|(id, sha)| id == app_id && sha256.is_none_or(|want| sha == want))
                .cloned()
                .collect();
            keys.into_iter().filter_map(|k| map.remove(&k)).collect()
        };
        for cell in removed {
            if let Some(backend) = cell.get() {
                backend.trim_idle(Duration::ZERO);
            }
        }
    }

    /// A package went (removed or replaced): its compiled component too.
    pub fn forget(&self, sha256: &str) {
        let removed: Vec<Arc<BackendCell>> = {
            let mut map = self.backends.locked();
            let keys: Vec<(String, String)> = map
                .keys()
                .filter(|(_, sha)| sha == sha256)
                .cloned()
                .collect();
            keys.into_iter().filter_map(|k| map.remove(&k)).collect()
        };
        self.probe_specs.locked().remove(sha256);
        self.background_specs.locked().remove(sha256);
        for cell in removed {
            if let Some(backend) = cell.get() {
                backend.trim_idle(Duration::ZERO);
            }
        }
        sbm_app_runtime::engine::remove_cached_component(sha256, &self.cache);
    }

    /// What the calls of [app_id]'s component [sha256] used since it was
    /// loaded; none before its first call.
    pub fn usage(&self, app_id: &str, sha256: &str) -> Option<Usage> {
        self.backends
            .locked()
            .get(&(app_id.to_string(), sha256.to_string()))?
            .get()
            .map(|b| b.usage())
            .filter(|u| u.total().calls > 0)
    }

    /// Evicts idle resident Wasmtime Stores older than [max_age] across all
    /// loaded app backends.
    pub fn trim_idle_instances(&self, max_age: Duration) -> usize {
        let backends: Vec<Arc<Backend>> = self
            .backends
            .locked()
            .values()
            .filter_map(|c| c.get().cloned())
            .collect();
        backends.iter().map(|b| b.trim_idle(max_age)).sum()
    }

    /// Removes all metric series published by [app_id].
    pub fn remove_plugin_metrics(&self, app_id: &str) {
        self.metrics.remove_plugin(app_id);
    }

    /// Closes and removes [app_id]'s isolated persistent store (`apps/stores/<app_id>`).
    pub async fn remove_plugin_store(&self, app_id: &str) {
        self.stores.remove_plugin(app_id).await;
    }

    /// Drops cached probe, background and hook state for [app_id], cancels any
    /// in-flight background runs and hooks, and bumps its epoch so finishing runs never
    /// commit orphan state. Returns the new epoch.
    pub fn remove_plugin_probes(&self, app_id: &str) -> u64 {
        self.probe_scheduler.locked().remove_plugin(app_id);
        self.watch_last_run.locked().retain(|(id, _), _| id != app_id);
        self.notice_limiter.locked().remove_plugin(app_id);
        let (new_epoch, old_cancel) = {
            let mut guard_sems = self.guard_per_app.locked();
            let mut cancels = self.background_cancels.locked();
            let mut epochs = self.probe_app_epochs.locked();
            epochs.bump_app(app_id);
            let epoch = epochs.current(app_id);
            guard_sems.remove(app_id);
            (epoch, cancels.remove(app_id).map(|(_, tx)| tx))
        };
        if let Some(tx) = old_cancel {
            let _ = tx.send(true);
        }
        // After the epoch: a hook visit writes only while it still holds.
        self.hooks.locked().forget(app_id);
        self.metrics.forget_watches(app_id);
        self.forget_app_backend(app_id, None);
        self.breakers.locked().remove(app_id);
        self.cancel_agent_commands(app_id);
        new_epoch
    }

    /// Why [app_id] is stopped for failing over and over, when it is: nothing of
    /// it runs until [`Self::resume`], its replacement or its approval.
    pub fn stopped(&self, app_id: &str) -> Option<Tripped> {
        self.breakers.locked().get(app_id).and_then(|(_, tripped)| *tripped)
    }

    /// Whether nothing of [app_id] may run: stopped, or withdrawn.
    pub fn halted(&self, app_id: &str) -> bool {
        self.stopped(app_id).is_some() || self.revoked(app_id).is_some()
    }

    /// Why ServerBox withdrew [app_id]'s installed version, when it did.
    pub fn revoked(&self, app_id: &str) -> Option<Value> {
        self.revoked.locked().get(app_id).cloned()
    }

    /// Why a package was withdrawn, when it was, installed or not.
    pub fn withdrawn(&self, app_id: &str, version: &str, publisher_key: Option<&str>) -> Option<Value> {
        self.revocations
            .locked()
            .0
            .find(app_id, version, publisher_key)
            .map(|entry| entry.reason.clone())
    }

    /// Takes in [list] when it is newer than the one in force, or retries
    /// writing `revoked.json` when the active list has not yet been persisted.
    pub fn set_revocations(&self, list: Revocations) -> std::io::Result<()> {
        let mut guard = self.revocations.locked();
        let (ref mut current, ref mut persisted) = *guard;
        let is_newer = current.is_older_than(&list);
        if !is_newer && (*persisted || !current.is_same_as(&list)) {
            return Ok(());
        }
        let kept = list.raw().map_or(Ok(()), |raw| {
            use std::io::Write as _;
            let dir = self.cache.parent().unwrap_or(&self.cache);
            std::fs::create_dir_all(dir)?;
            let part = dir.join(".revoked.json.part");
            let mut opts = std::fs::OpenOptions::new();
            opts.write(true).create(true).truncate(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt as _;
                opts.mode(0o600);
            }
            let write_res = opts
                .open(&part)
                .and_then(|mut file| {
                    file.write_all(raw.as_bytes())?;
                    file.sync_all()
                })
                .and_then(|()| std::fs::rename(&part, dir.join("revoked.json")));
            if write_res.is_err() {
                let _ = std::fs::remove_file(&part);
            }
            write_res
        });
        // In force now, also where it could not be kept.
        if is_newer {
            *current = list;
        }
        *persisted = kept.is_ok();
        kept
    }

    /// Holds the installed apps ([id, version, publisher key]) to the list in
    /// force: those withdrawn and why. Newly withdrawn apps have their epoch
    /// bumped and background runs and jobs atomically cancelled.
    pub fn check_revoked(&self, installed: &[(String, String, Option<String>)]) -> HashMap<String, Value> {
        let now: HashMap<String, Value> = installed
            .iter()
            .filter_map(|(id, version, key)| Some((id.clone(), self.withdrawn(id, version, key.as_deref())?)))
            .collect();
        let before = std::mem::replace(&mut *self.revoked.locked(), now.clone());
        for id in now.keys().filter(|id| !before.contains_key(*id)) {
            self.breakers.locked().remove(id);
            let (old_cancel, old_job) = {
                let mut cancels = self.background_cancels.locked();
                let mut epochs = self.probe_app_epochs.locked();
                epochs.bump_app(id);
                let cancel = cancels.remove(id).map(|(_, tx)| tx);
                let job = self.jobs.locked().remove(id).and_then(|s| s.last);
                (cancel, job)
            };
            if let Some(tx) = old_cancel {
                let _ = tx.send(true);
            }
            if let Some(last) = old_job
                && last.job.running()
            {
                last.job.cancel();
            }
            // After bumping epoch: drop cached subscriptions, metrics/watches,
            // resident backend cells, and rate state.
            self.hooks.locked().forget(id);
            self.remove_plugin_metrics(id);
            self.forget_app_backend(id, None);
            self.cancel_agent_commands(id);
        }
        now
    }

    /// Lets [app_id] run again and returns its new lifecycle epoch; `None` when
    /// it was not stopped.
    pub fn resume(&self, app_id: &str) -> Option<u64> {
        let new_epoch = {
            let mut breakers = self.breakers.locked();
            if !breakers.get(app_id).is_some_and(|(_, tripped)| tripped.is_some()) {
                return None;
            }
            breakers.remove(app_id);
            let mut epochs = self.probe_app_epochs.locked();
            epochs.bump_app(app_id);
            epochs.current(app_id)
        };
        let old_cancel = {
            let mut cancels = self.background_cancels.locked();
            if cancels.get(app_id).is_some_and(|(ep, _)| *ep < new_epoch) {
                cancels.remove(app_id).map(|(_, tx)| tx)
            } else {
                None
            }
        };
        if let Some(tx) = old_cancel {
            let _ = tx.send(true);
        }
        // Clear cached hook discovery backoff and rate state so `PluginEnabled`
        // emitted right after resume is not suppressed by pre-trip failures.
        self.hooks.locked().forget(app_id);
        self.metrics.forget_watches(app_id);
        Some(new_epoch)
    }

    /// Takes in how a call of [app_id]'s [entry] ended: the reason when this one
    /// stops the app, whose background runs are cancelled then.
    pub fn note_outcome(
        &self,
        app_id: &str,
        expected_epoch: u64,
        entry: ExportKind,
        outcome: Result<(), &InvokeError>,
    ) -> Option<Tripped> {
        let tripped = {
            let mut breakers = self.breakers.locked();
            // With the lock: [`Self::remove_plugin_probes`] moves the epoch on and
            // then clears the count, so one of before is not counted after.
            if self.probe_app_epoch(app_id) != expected_epoch {
                return None;
            }
            let (breaker, stopped) = breakers.entry(app_id.to_string()).or_default();
            if stopped.is_some() {
                return None;
            }
            *stopped = breaker.record(entry, outcome);
            (*stopped)?
        };
        // Respect lock order `background_cancels -> probe_app_epochs -> jobs -> agent_cancels`
        // and verify the lifecycle epoch before snapshotting jobs or in-flight
        // agent commands so a concurrent resume/upgrade is untouched.
        let (tx, old_job, agent_tokens) = {
            let mut cancels = self.background_cancels.locked();
            let epochs = self.probe_app_epochs.locked();
            if epochs.current(app_id) != expected_epoch {
                return Some(tripped);
            }
            let cancel = if cancels.get(app_id).is_some_and(|(ep, _)| *ep == expected_epoch) {
                cancels.remove(app_id).map(|(_, tx)| tx)
            } else {
                None
            };
            // Keep the job slot intact so polling `apps.job(app)` still
            // returns the failed job's state and error after a breaker trip.
            let job = self.jobs.locked().get(app_id).and_then(|s| s.last.clone());
            let tokens: Vec<fl_pi_llm::host::Cancel> = self
                .agent_cancels
                .locked()
                .get(app_id)
                .map(|v| v.iter().map(|(_, c)| c.clone()).collect())
                .unwrap_or_default();
            (cancel, job, tokens)
        };
        if let Some(tx) = tx {
            let _ = tx.send(true);
        }
        if let Some(last) = old_job
            && last.job.running()
        {
            last.job.cancel();
        }
        for token in agent_tokens {
            token.cancel();
        }
        if self.probe_app_epoch(app_id) == expected_epoch {
            // What it published says nothing of the machine any more.
            self.remove_plugin_metrics(app_id);
        }
        Some(tripped)
    }

    /// Subscribes to the cancellation signal for [app_id]'s background runs.
    pub fn background_cancel_rx(&self, app_id: &str) -> tokio::sync::watch::Receiver<bool> {
        let (rx, replaced) = {
            let mut map = self.background_cancels.locked();
            let epoch = self.probe_app_epoch(app_id);
            if let Some((ep, tx)) = map.get(app_id)
                && *ep == epoch
            {
                return tx.subscribe();
            }
            let (tx, rx) = tokio::sync::watch::channel(false);
            let old = map.insert(app_id.to_string(), (epoch, tx)).map(|(_, tx)| tx);
            (rx, old)
        };
        if let Some(old_tx) = replaced {
            let _ = old_tx.send(true);
        }
        rx
    }

    /// Subscribes to the cancellation signal for [app_id]'s background runs
    /// only if its lifecycle epoch still equals [expected_epoch], returning
    /// `None` without inserting an orphan entry when the app was already
    /// removed or replaced.
    pub fn background_cancel_rx_if_epoch(
        &self,
        app_id: &str,
        expected_epoch: u64,
    ) -> Option<tokio::sync::watch::Receiver<bool>> {
        let (rx, replaced) = {
            let mut map = self.background_cancels.locked();
            let epoch = self.probe_app_epoch(app_id);
            if epoch != expected_epoch {
                return None;
            }
            if let Some((ep, tx)) = map.get(app_id)
                && *ep == epoch
            {
                return Some(tx.subscribe());
            }
            let (tx, rx) = tokio::sync::watch::channel(false);
            let old = map.insert(app_id.to_string(), (epoch, tx)).map(|(_, tx)| tx);
            (rx, old)
        };
        if let Some(old_tx) = replaced {
            let _ = old_tx.send(true);
        }
        Some(rx)
    }

    /// Acquires the per-app removal lock so concurrent `DELETE` requests run
    /// serially instead of racing past `PluginDisabling`.
    pub async fn lock_removing(self: &Arc<Self>, app_id: &str) -> RemovingGuard {
        let mutex = self.removing.locked().entry(app_id.to_string()).or_default().clone();
        // Keep a cleanup guard active across `.await` so even a cancelled waiter
        // prunes the entry once no other holder remains.
        let mut guard = RemovingGuard { apps: self.clone(), app_id: app_id.to_string(), _guard: None };
        guard._guard = Some(mutex.lock_owned().await);
        guard
    }

    /// Returns the current lifecycle epoch for [app_id]'s probes.
    pub fn probe_app_epoch(&self, app_id: &str) -> u64 {
        self.probe_app_epochs.locked().current(app_id)
    }

    /// [app]'s own folder, made (0700) when it is not there.
    pub fn data_dir(&self, app: &str) -> std::io::Result<PathBuf> {
        let dir = self.data.join(app);
        std::fs::create_dir_all(&dir)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700))?;
        }
        Ok(dir)
    }

    /// [app]'s own folder, made (0700) when it is not there, only if its
    /// lifecycle epoch still matches [expected_epoch] (serialized with
    /// [`Self::forget_data`] so an uninstall cannot leave an orphan folder).
    pub fn data_dir_if_epoch(&self, app: &str, expected_epoch: u64) -> std::io::Result<Option<PathBuf>> {
        let _io = self.data_io_lock.locked();
        if self.probe_app_epoch(app) != expected_epoch {
            return Ok(None);
        }
        self.data_dir(app).map(Some)
    }

    /// [app] went: its job cancelled and forgotten, so neither outlives it
    /// nor shows to an app installed under its id later; the job, to wait
    /// for.
    pub fn end_jobs(&self, app: &str) -> Option<Arc<AppJob>> {
        let last = self.jobs.locked().remove(app).and_then(|s| s.last)?;
        if last.job.running() {
            last.job.cancel();
        }
        Some(last)
    }

    /// Account credentials changed or backup restored: atomically bump the
    /// global lifecycle epoch (invalidating even apps with implicit epoch 0),
    /// then cancel and drop every running app job and background/probe run.
    ///
    /// Lock ordering matches [`Self::background_cancel_rx`] and
    /// [`Self::begin_if_epoch`] (`background_cancels` -> `probe_app_epochs` ->
    /// `jobs`) so a concurrent caller cannot insert a new-epoch job or cancel
    /// sender before the drain completes.
    pub fn end_all_jobs(&self) {
        let (jobs, cancels): (Vec<Arc<AppJob>>, Vec<tokio::sync::watch::Sender<bool>>) = {
            let mut guard_sems = self.guard_per_app.locked();
            let mut cancels = self.background_cancels.locked();
            let mut epochs = self.probe_app_epochs.locked();
            epochs.bump_all();
            guard_sems.clear();
            let jobs = self
                .jobs
                .locked()
                .drain()
                .filter_map(|(_, slot)| slot.last)
                .collect();
            let drained_cancels = cancels.drain().map(|(_, (_, tx))| tx).collect();
            (jobs, drained_cancels)
        };
        for app_job in jobs {
            if app_job.job.running() {
                app_job.job.cancel();
            }
        }
        for tx in cancels {
            let _ = tx.send(true);
        }
        // After the epoch, as in [`Self::remove_plugin_probes`].
        self.hooks.locked().forget_all();
        self.metrics.forget_all_watches();
        self.breakers.locked().clear();
        self.cancel_all_agent_commands();
    }

    /// [app] went: its folder too.
    pub fn forget_data(&self, app: &str) {
        let _io = self.data_io_lock.locked();
        let dir = self.data.join(app);
        if dir.exists()
            && let Err(e) = std::fs::remove_dir_all(&dir)
        {
            tracing::warn!("app {app}: removing {}: {e}", dir.display());
        }
    }

    /// A new job for [app], unless one is running.
    pub fn begin(&self, app: &str, function: &str) -> Option<Arc<AppJob>> {
        let mut jobs = self.jobs.locked();
        begin_locked(&mut jobs, app, function)
    }

    /// A new job for [app], serialized with [`Self::remove_plugin_probes`]'s
    /// epoch increment so a removal racing between request preparation and job
    /// creation cannot leave a newly inserted job behind.
    pub fn begin_if_epoch(
        &self,
        app: &str,
        function: &str,
        expected_epoch: u64,
    ) -> Result<Arc<AppJob>, BeginError> {
        let epochs = self.probe_app_epochs.locked();
        if epochs.current(app) != expected_epoch {
            return Err(BeginError::StaleEpoch);
        }
        let mut jobs = self.jobs.locked();
        begin_locked(&mut jobs, app, function).ok_or(BeginError::Busy)
    }

    /// [app]'s job running now, or its last.
    pub fn job(&self, app: &str) -> Option<Arc<AppJob>> {
        self.jobs.locked().get(app).and_then(|s| s.last.clone())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn app_job_has_output_ignores_synthetic_host_lines() {
        let apps = Apps::new(None);
        let app_job = apps.begin("serverbox.test", "run").unwrap();
        app_job.job.push("✕ permissionDenied: sudo");
        assert!(!app_job.view(0).has_output);
        app_job.record_output("working");
        assert!(app_job.view(0).has_output);
    }

    #[test]
    fn begin_if_epoch_rejects_stale_epoch_and_busy_slot() {
        let apps = Apps::new(None);
        let epoch = apps.probe_app_epoch("serverbox.test");
        let first = apps.begin_if_epoch("serverbox.test", "run", epoch).unwrap();
        assert_eq!(
            apps.begin_if_epoch("serverbox.test", "run", epoch).err(),
            Some(BeginError::Busy)
        );
        first.job.finish(crate::stacks::job::JobState::Succeeded, None);

        apps.remove_plugin_probes("serverbox.test");
        assert_eq!(
            apps.begin_if_epoch("serverbox.test", "run", epoch).err(),
            Some(BeginError::StaleEpoch)
        );
        assert!(apps.begin_if_epoch("serverbox.test", "run", apps.probe_app_epoch("serverbox.test")).is_ok());
    }

    #[test]
    fn faults_of_before_a_replacement_are_not_the_new_ones() {
        let apps = Apps::new(None);
        let app = "serverbox.test";
        let trap = InvokeError::Trap(String::new());
        let fault = |epoch| apps.note_outcome(app, epoch, ExportKind::Api, Err(&trap));
        let old = apps.probe_app_epoch(app);
        for _ in 1..sbm_app_runtime::breaker::TRIP_AFTER {
            assert_eq!(fault(old), None);
        }
        apps.remove_plugin_probes(app);
        assert_eq!(fault(old), None, "of the one replaced");
        for _ in 1..sbm_app_runtime::breaker::TRIP_AFTER {
            assert_eq!(fault(apps.probe_app_epoch(app)), None);
        }
        // Calling resume before the breaker trips must not clear the fault count.
        assert!(apps.resume(app).is_none());
        assert!(fault(apps.probe_app_epoch(app)).is_some());
        assert!(apps.stopped(app).is_some());
        assert!(apps.resume(app).is_some());
        assert!(apps.stopped(app).is_none());

        // Re-trip and confirm end_all_jobs resets all breakers.
        for _ in 0..sbm_app_runtime::breaker::TRIP_AFTER {
            let _ = fault(apps.probe_app_epoch(app));
        }
        assert!(apps.stopped(app).is_some());
        apps.end_all_jobs();
        assert!(apps.stopped(app).is_none(), "every app starts over");
    }

    #[test]
    fn end_all_jobs_cancels_running_jobs_and_bumps_implicit_zero_epochs() {
        let apps = Apps::new(None);
        let rx = apps.background_cancel_rx("serverbox.test");
        let job = apps.begin("serverbox.test", "run").unwrap();
        // `serverbox.never_touched` was never written to `per_app` (implicit epoch 0).
        let untouched_epoch = apps.probe_app_epoch("serverbox.never_touched");
        assert_eq!(untouched_epoch, 0);

        apps.end_all_jobs();

        assert!(job.job.cancel_token().is_cancelled());
        assert!(apps.job("serverbox.test").is_none());
        assert!(*rx.borrow());
        assert_ne!(apps.probe_app_epoch("serverbox.never_touched"), untouched_epoch);
        assert_eq!(
            apps.begin_if_epoch("serverbox.never_touched", "run", untouched_epoch).err(),
            Some(BeginError::StaleEpoch)
        );
    }

    #[test]
    fn resume_bumps_epoch_and_isolates_stale_outcomes_and_cancels() {
        let apps = Apps::new(None);
        let app = "serverbox.test";
        let trap = InvokeError::Trap(String::new());
        let old_epoch = apps.probe_app_epoch(app);
        let old_rx = apps.background_cancel_rx(app);

        for _ in 0..sbm_app_runtime::breaker::TRIP_AFTER {
            let _ = apps.note_outcome(app, old_epoch, ExportKind::Api, Err(&trap));
        }
        assert!(apps.stopped(app).is_some());
        assert!(*old_rx.borrow());

        let new_epoch = apps.resume(app).expect("resumed stopped app");
        assert_eq!(new_epoch, apps.probe_app_epoch(app));
        assert_ne!(new_epoch, old_epoch);
        let new_rx = apps.background_cancel_rx(app);
        assert!(!*new_rx.borrow());

        // Late failures from before resume must neither trip the breaker nor cancel new runs.
        for _ in 0..sbm_app_runtime::breaker::TRIP_AFTER {
            assert_eq!(apps.note_outcome(app, old_epoch, ExportKind::Api, Err(&trap)), None);
        }
        assert!(apps.stopped(app).is_none());
        assert!(!*new_rx.borrow());
    }

    #[test]
    fn background_cancel_rx_cancels_replaced_older_epoch_sender() {
        let apps = Apps::new(None);
        let app = "serverbox.test";
        let old_rx = apps.background_cancel_rx(app);
        apps.probe_app_epochs.locked().bump_app(app);
        let new_rx = apps.background_cancel_rx(app);
        assert!(*old_rx.borrow());
        assert!(!*new_rx.borrow());
    }

    #[test]
    fn check_revoked_bumps_epoch_cancels_background_and_jobs_and_blocks_stale_begin() {
        let apps = Apps::new(None);
        let app = "acme.test";
        let old_epoch = apps.probe_app_epoch(app);
        let rx = apps.background_cancel_rx(app);
        let job = apps.begin_if_epoch(app, "run", old_epoch).unwrap();

        apps.set_revocations(Revocations::unsigned(
            1,
            serde_json::json!([{ "id": app, "versions": ["1.0.0"], "reason": "Bad" }]),
        ))
        .unwrap();
        let revoked = apps.check_revoked(&[(app.to_string(), "1.0.0".to_string(), None)]);
        assert!(revoked.contains_key(app));
        assert!(apps.revoked(app).is_some());
        assert!(apps.halted(app));
        assert!(*rx.borrow());
        assert!(job.job.cancel_token().is_cancelled());
        assert!(apps.job(app).is_none());
        assert_ne!(apps.probe_app_epoch(app), old_epoch);
        assert_eq!(
            apps.begin_if_epoch(app, "run", old_epoch).err(),
            Some(BeginError::StaleEpoch)
        );
    }

    #[test]
    fn set_revocations_retries_persistence_for_same_unpersisted_list() {
        let tmp = tempfile::tempdir().unwrap();
        let db_file = tmp.path().join("agent.db");
        let apps = Apps::new(Some(&db_file));
        let revoked_path = Apps::dir_beside(&db_file).join("revoked.json");
        std::fs::create_dir_all(&revoked_path).unwrap();

        let list = Revocations::unsigned(
            1,
            serde_json::json!([{ "id": "acme.test", "versions": ["1.0.0"], "reason": "Bad" }]),
        );
        assert!(apps.set_revocations(list.clone()).is_err());
        assert!(apps.withdrawn("acme.test", "1.0.0", None).is_some());

        std::fs::remove_dir_all(&revoked_path).unwrap();
        apps.set_revocations(list).unwrap();
        assert!(revoked_path.is_file());
    }
}
