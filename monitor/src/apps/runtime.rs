//! A desk app's backend: thin Monitor host adapter over the shared
//! [`sbm_app_runtime::runtime::ComponentBackend`].
//!
//! All Wasmtime compilation, caching, WIT marshalling, memory/table/CPU
//! budgeting, and isolation live in `sbm_app_runtime`; this module implements
//! [`AppHost`] against Monitor's local machine services (`exec`, `sudo`,
//! `stores`, `stacks`, `agent`, `reqwest`, `Job`).

use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use async_trait::async_trait;
use sbm_app_runtime::background::{BackgroundSpec, Notice, NoticeSeverity, TaskCadence, TaskSchedule};
use sbm_app_runtime::guards::{GuardDef, OnFailure};
use sbm_app_runtime::hooks::{HookEvent, HookKind, settle_subscription};
use sbm_app_runtime::package::Manifest;
use sbm_app_runtime::probes::{ProbeDef, ProbeResult};
use sbm_app_runtime::profile::Usage;
use sbm_app_runtime::runtime::wit::sbm::app::{host as wit_host, http as wit_http};
use sbm_app_runtime::runtime::wit::sbm::monitor::agent as wit_agent;
use sbm_app_runtime::runtime::{
    AppHost, ComponentBackend, ExecOutput, ExportKind, HttpLineStream, HttpLines, InvokeError,
    PureSpecHost,
};
use sbm_app_runtime::settings::SettingDef;
use serde_json::Value;
use tokio::sync::{mpsc, watch};
use zeroize::Zeroizing;

use super::AppJob;
use crate::api::desk::{DeskEvent, Level as NoticeLevel, Source as NoticeSource};
use crate::agent_mode::command::{self, Spec, Stream};
use crate::api::server::AppState;
use crate::stacks::job::Job;
use crate::utils::lock::LockExt;

pub use sbm_app_runtime::runtime::{AppError, CALL_WALL, HOOK_WALL, MAX_MEMORY};

/// A job's script's longest run: an install over a slow line.
pub(crate) const JOB_SCRIPT_TIMEOUT: Duration = Duration::from_secs(3 * 3600);
/// What a script's output may hold, each stream.
const MAX_OUTPUT: usize = 8 << 20;
/// A log line from an app.
const MAX_LOG: usize = sbm_app_runtime::runtime::MAX_LOG;
/// A private file's contents, and how many a job may hold.
const MAX_PRIVATE_FILE: usize = 64 << 10;
#[cfg(unix)]
const MAX_PRIVATE_FILES: usize = 8;
/// What `http.fetch` reads of a body.
const MAX_FETCH: usize = 8 << 20;
/// What `http.download` writes.
const MAX_DOWNLOAD: usize = 64 << 20;
/// One line of `http.fetch-lines`.
const MAX_LINE: usize = 1 << 20;
const FETCH_TIMEOUT: Duration = Duration::from_secs(30);

/// The service an app offers: its functions by kind.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Kind {
    Call,
    Job,
    Ui,
    Hook,
    Probe,
    Background,
    Command,
}

impl From<Kind> for ExportKind {
    fn from(k: Kind) -> Self {
        match k {
            Kind::Call => Self::Api,
            Kind::Job => Self::Job,
            Kind::Ui => Self::Ui,
            Kind::Hook => Self::Hook,
            Kind::Probe => Self::Probe,
            Kind::Background => Self::Background,
            Kind::Command => Self::Command,
        }
    }
}

/// Why a call did not answer with the app's own value or error.
#[derive(Debug)]
pub enum Failure {
    /// No such function in the app's `api` or `jobs`.
    Unknown,
    /// The parameters do not fit its types.
    Arguments(String),
    /// Its own `error`.
    App(AppError),
    /// Out of CPU or memory, or a trap.
    Trap(String),
    Deadline,
    Cancelled,
}

impl From<InvokeError> for Failure {
    fn from(err: InvokeError) -> Self {
        match err {
            InvokeError::UnknownMethod => Self::Unknown,
            InvokeError::InvalidArguments(m) => Self::Arguments(m),
            InvokeError::App(e) => Self::App(e),
            InvokeError::Trap(m) => Self::Trap(m),
            InvokeError::CpuLimitExceeded => Self::Trap("cpu budget exceeded".into()),
            InvokeError::DeadlineExceeded => Self::Deadline,
            InvokeError::Cancelled => Self::Cancelled,
        }
    }
}

use sbm_app_runtime::manager::AbortOnDrop;

/// A package's backend, compiled and linked by `sbm_app_runtime`.
pub struct Backend {
    inner: ComponentBackend,
}

fn log_guest_message(app: &str, prefix: &str, level: wit_host::Level, message: String) {
    use wit_host::Level;
    let message: String = message.chars().filter(|c| !c.is_control()).take(MAX_LOG).collect();
    match level {
        Level::Debug => tracing::debug!(app = %app, "{prefix}: {message}"),
        Level::Info => tracing::info!(app = %app, "{prefix}: {message}"),
        Level::Warn => tracing::warn!(app = %app, "{prefix}: {message}"),
        Level::Error => tracing::error!(app = %app, "{prefix}: {message}"),
    }
}

/// Why a backend did not load.
#[derive(Debug, Clone)]
pub enum LoadError {
    /// An API 1 backend: a core module, which is not run any more.
    // TODO: remove once no agent has one installed.
    CoreModule,
    /// Missing bytes, or a component that failed to compile or link.
    Invalid(String),
}

impl std::fmt::Display for LoadError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::CoreModule => f.write_str("a core module, not a component"),
            Self::Invalid(e) => f.write_str(e),
        }
    }
}

/// Whether [bytes] carry the binary header of a core module (`\0asm`, version
/// 1) rather than a component (`\0asm`, version `0x0d`, layer 1).
fn is_core_module(bytes: &[u8]) -> bool {
    bytes.get(..8) == Some(b"\0asm\x01\x00\x00\x00")
}

/// [outcome] of a call of [app]'s [entry], [`counted`].
async fn settled<T>(
    state: &Arc<AppState>,
    app: &str,
    expected_epoch: u64,
    entry: ExportKind,
    outcome: Result<T, InvokeError>,
) -> Result<T, Failure> {
    counted(state, app, expected_epoch, entry, outcome.as_ref().map(|_| ())).await;
    outcome.map_err(Failure::from)
}

/// Has [app]'s breaker (`Apps::note_outcome`) count how a call of its [entry]
/// ended: the owner is told when it stops the app.
async fn counted(state: &Arc<AppState>, app: &str, expected_epoch: u64, entry: ExportKind, outcome: Result<(), &InvokeError>) {
    let Some(tripped) = state.apps.note_outcome(app, expected_epoch, entry, outcome) else { return };
    tracing::warn!(%app, "app stopped, it kept failing: {tripped:?}");
    let params = serde_json::json!({ "app": app, "fault": tripped.fault });
    let told = state
        .desk
        .notify(
            &state.db,
            NoticeLevel::Warning,
            NoticeSource::App(app.to_string()),
            &format!("{app} was stopped"),
            "It failed several times in a row.",
            Some(("app.stopped", &params)),
        )
        .await;
    if let Err(e) = told {
        tracing::warn!(%app, "app stopped notice: {e}");
    }
    state.desk.send(DeskEvent::Apps);
}

impl Backend {
    /// From the component's bytes ([sha256] their digest), through [cache].
    pub fn load(bytes: &[u8], sha256: &str, cache: &Path) -> Result<Self, LoadError> {
        if is_core_module(bytes) {
            return Err(LoadError::CoreModule);
        }
        let inner = ComponentBackend::load(bytes, sha256, cache).map_err(LoadError::Invalid)?;
        Ok(Self { inner })
    }

    /// The function names of [kind].
    pub fn names(&self, kind: Kind) -> Vec<&str> {
        self.inner.names(kind.into())
    }

    /// Permissions statically required by the component's imported WIT interfaces
    /// that are absent from [declared].
    pub fn missing_permissions(&self, declared: &[String]) -> Vec<String> {
        self.inner.missing_permissions(declared)
    }

    /// Whether the component exports declarative native UI (`sbm:app/ui`).
    pub fn has_native_ui(&self) -> bool {
        self.inner.has_native_ui()
    }

    /// Whether the component exports a compact server card (`ui.card`).
    pub fn has_server_card(&self) -> bool {
        self.inner.has_server_card()
    }

    /// Whether the component exports declarative probes (`probes.spec` & `probes.parse`).
    pub fn has_probes(&self) -> bool {
        self.inner.has_probes()
    }

    /// Queries the component's declared probe list with a zero-capability host.
    pub async fn probe_spec(&self, state: &Arc<AppState>, app: &str, expected_epoch: u64) -> Result<Vec<ProbeDef>, Failure> {
        let outcome = self.inner.probe_spec(Vec::new(), Arc::new(PureSpecHost), None).await;
        settled(state, app, expected_epoch, ExportKind::Probe, outcome).await
    }

    /// Delivers host-collected probe payloads to `probes.parse()` using a
    /// restricted background host (allows `log`, `status`, `metrics`, and the
    /// plugin's isolated `store`; denies `exec`, `exec_root`, and `http`).
    pub async fn probe_parse(
        &self,
        app_id: String,
        permissions: Vec<String>,
        state: Arc<AppState>,
        results: &[ProbeResult],
        expected_epoch: u64,
        cancel: Option<watch::Receiver<bool>>,
    ) -> Result<(), Failure> {
        let (_, settings) = load_declared(&state.db, &app_id).await;
        let host: Arc<dyn AppHost> = Arc::new(ProbeParseHost {
            app_id: app_id.clone(),
            state: state.clone(),
            settings,
            expected_epoch,
        });
        let outcome = self.inner.probe_parse(results, permissions, host, cancel).await;
        settled(&state, &app_id, expected_epoch, ExportKind::Probe, outcome).await
    }

    /// Whether the component answers for what [manifest] declares of it.
    pub fn check_exports(&self, manifest: &Manifest) -> Result<(), String> {
        manifest.check_exports(&self.inner)
    }

    /// Asks `guards.check` with [params] ([`GuardedAction::params`]) as [ctx]
    /// allows, bounded by [wall] (the remaining budget of [def]'s timeout).
    pub async fn guard(
        &self,
        params: &Value,
        def: &GuardDef,
        wall: Duration,
        ctx: Ctx,
        cancel: watch::Receiver<bool>,
    ) -> Result<Value, InvokeError> {
        let permissions = ctx.grant.permissions.clone();
        let (state, app, epoch) = (ctx.grant.state.clone(), ctx.grant.app.clone(), ctx.expected_epoch);
        let outcome = self
            .inner
            .invoke_with_wall(ExportKind::Guard, "check", params, permissions, Arc::new(ctx), Some(cancel), wall)
            .await;
        // One that refuses when it fails is not stopped for failing: that would
        // let through what it is there to stop. Treat malformed verdicts on
        // fail-open guards as faults so repeated bad responses trip the breaker.
        if def.on_failure == OnFailure::Allow {
            let malformed = InvokeError::Trap("malformed guard verdict".into());
            let breaker_outcome = match &outcome {
                Ok(v) if v["tag"] == "allow" || (v["tag"] == "deny" && v["val"].is_string()) => {
                    Ok(())
                }
                Ok(_) => Err(&malformed),
                Err(e) => Err(e),
            };
            counted(&state, &app, epoch, ExportKind::Guard, breaker_outcome).await;
        }
        outcome
    }

    /// Whether the component exports typed lifecycle hooks (`sbm:app/hooks`).
    pub fn has_hooks(&self) -> bool {
        self.inner.has_hooks()
    }

    /// The hook kinds the component subscribes to, asked with a
    /// zero-capability host; `None` after a transient failure.
    pub async fn hooks_subscribed(
        &self,
        state: &Arc<AppState>,
        app: &str,
        expected_epoch: u64,
        cancel: watch::Receiver<bool>,
    ) -> Option<Vec<HookKind>> {
        let answer = self.inner.hooks_subscribed(Vec::new(), Arc::new(PureSpecHost), Some(cancel)).await;
        counted(state, app, expected_epoch, ExportKind::Hook, answer.as_ref().map(|_| ())).await;
        settle_subscription(answer)
    }

    /// Delivers [event] to `hooks.on-event` as [ctx] ([`Ctx::for_hook`]) allows.
    pub async fn invoke_hook(&self, event: &HookEvent, ctx: Ctx, cancel: watch::Receiver<bool>) -> Result<(), Failure> {
        let permissions = ctx.grant.permissions.clone();
        let (state, app, epoch) = (ctx.grant.state.clone(), ctx.grant.app.clone(), ctx.expected_epoch);
        let outcome = self.inner.invoke_hook(event, permissions, Arc::new(ctx), Some(cancel)).await;
        settled(&state, &app, epoch, ExportKind::Hook, outcome).await
    }

    /// Whether the component exports `sbm:monitor/background` (`spec`, `run-watch`,
    /// `run-task`).
    pub fn has_background(&self) -> bool {
        self.inner.has_background()
    }

    /// Queries the component's declared background watches and tasks with a
    /// zero-capability host.
    pub async fn background_spec(&self, state: &Arc<AppState>, app: &str, expected_epoch: u64) -> Result<BackgroundSpec, Failure> {
        let outcome = self.inner.background_spec(Vec::new(), Arc::new(PureSpecHost), None).await;
        settled(state, app, expected_epoch, ExportKind::Background, outcome).await
    }

    /// Runs a declared periodic watch hook (`background.run-watch`).
    #[allow(clippy::too_many_arguments)]
    pub async fn background_run_watch(
        &self,
        app_id: String,
        permissions: Vec<String>,
        state: Arc<AppState>,
        watch_id: &str,
        wall: Duration,
        expected_epoch: u64,
        cancel: Option<watch::Receiver<bool>>,
    ) -> Result<(), Failure> {
        let (exec_allow, settings) = load_declared(&state.db, &app_id).await;
        let host: Arc<dyn AppHost> = Arc::new(BackgroundHost {
            app_id: app_id.clone(),
            state: state.clone(),
            exec_allow,
            settings,
            expected_epoch,
            deadline: Instant::now() + wall,
        });
        let outcome = self.inner.background_run_watch(watch_id, permissions, host, cancel, wall).await;
        settled(&state, &app_id, expected_epoch, ExportKind::Background, outcome).await
    }

    /// Runs a declared scheduled task (`background.run-task`) in unattended mode.
    #[allow(clippy::too_many_arguments)]
    pub async fn background_run_task(
        &self,
        app_id: String,
        permissions: Vec<String>,
        state: Arc<AppState>,
        task_id: &str,
        wall: Duration,
        expected_epoch: u64,
        cancel: Option<watch::Receiver<bool>>,
    ) -> Result<(), Failure> {
        let (exec_allow, settings) = load_declared(&state.db, &app_id).await;
        let host: Arc<dyn AppHost> = Arc::new(BackgroundHost {
            app_id: app_id.clone(),
            state: state.clone(),
            exec_allow,
            settings,
            expected_epoch,
            deadline: Instant::now() + wall,
        });
        let outcome = self.inner.background_run_task(task_id, permissions, host, cancel, wall).await;
        settled(&state, &app_id, expected_epoch, ExportKind::Background, outcome).await
    }

    /// What its calls used since it was loaded.
    pub fn usage(&self) -> Usage {
        self.inner.usage()
    }

    /// Evicts idle resident Wasmtime Stores older than [max_age] (or all idle
    /// Stores when `max_age` is zero).
    pub fn trim_idle(&self, max_age: Duration) -> usize {
        self.inner.trim_idle(max_age)
    }

    /// Runs [name] of [kind] with [args] (an object by parameter name, in
    /// camelCase) as [ctx] allows; its value as JSON. A job runs until it
    /// returns or its job is cancelled; a call runs for [`CALL_WALL`] at most.
    pub async fn invoke(&self, kind: Kind, name: &str, args: &Value, ctx: Ctx) -> Result<Value, Failure> {
        let permissions = ctx.grant.permissions.clone();
        let mut _cancel_guard = AbortOnDrop(None);
        let cancel_token = ctx.cancel.clone().or_else(|| {
            if kind == Kind::Job {
                ctx.app_job.as_ref().map(|j| j.job.cancel_token())
            } else {
                None
            }
        });
        let cancel_rx = if let Some(token) = cancel_token {
            let (tx, rx) = watch::channel(token.is_cancelled());
            let handle = tokio::spawn(async move {
                token.cancelled().await;
                let _ = tx.send(true);
            });
            _cancel_guard = AbortOnDrop(Some(handle));
            Some(rx)
        } else {
            None
        };

        let (state, app, epoch) = (ctx.grant.state.clone(), ctx.grant.app.clone(), ctx.expected_epoch);
        let host: Arc<dyn AppHost> = Arc::new(ctx);
        let wall = match kind {
            Kind::Job => None,
            Kind::Hook => Some(HOOK_WALL),
            Kind::Probe => Some(sbm_app_runtime::runtime::PROBE_WALL),
            Kind::Background => Some(sbm_app_runtime::runtime::BACKGROUND_SPEC_WALL),
            Kind::Call | Kind::Ui | Kind::Command => Some(CALL_WALL),
        };
        let outcome = self
            .inner
            .invoke_with_timeout(kind.into(), name, args, permissions, host, cancel_rx, wall)
            .await;
        settled(&state, &app, epoch, kind.into(), outcome).await
    }
}

/// Restricted host for background `probes.parse()` invocations: permits `log`,
/// `status`, `metrics` (`publish`/`query_*`), and the plugin's isolated `store`
/// while refusing command execution and network egress.
struct ProbeParseHost {
    app_id: String,
    state: Arc<AppState>,
    settings: Vec<SettingDef>,
    expected_epoch: u64,
}

impl ProbeParseHost {
    fn check_alive(&self) -> Result<(), AppError> {
        if self.state.apps.probe_app_epoch(&self.app_id) != self.expected_epoch {
            return Err(AppError::Cancelled);
        }
        Ok(())
    }
}

#[async_trait]
impl AppHost for ProbeParseHost {
    fn settings(&self) -> &[SettingDef] {
        &self.settings
    }

    async fn setting(&self, key: &str, secret: bool) -> Result<Option<Value>, AppError> {
        self.check_alive()?;
        super::settings::read(&self.state, &self.app_id, key, secret).await
    }

    fn resident_key(&self) -> Option<String> {
        Some(format!("probe\0{}", self.app_id))
    }

    fn plugin_id(&self) -> Option<&str> {
        Some(&self.app_id)
    }

    fn metric_target(&self) -> Option<String> {
        Some("local".to_string())
    }

    fn metric_store(&self) -> Option<Arc<sbm_app_runtime::metrics::MetricStore>> {
        Some(self.state.apps.metrics.clone())
    }

    async fn on_metrics_published(
        &self,
        plugin_id: &str,
        expected_plugin_epoch: Option<u64>,
        samples: Vec<sbm_app_runtime::metrics::MetricSample>,
    ) {
        if self.check_alive().is_err() {
            return;
        }
        persist_checked(&self.state, plugin_id, expected_plugin_epoch, &samples).await;
    }

    async fn log(&self, level: wit_host::Level, message: String) {
        log_guest_message(&self.app_id, "probe log", level, message);
    }

    async fn exec(&self, _script: String, _stdin: Option<Vec<u8>>) -> Result<ExecOutput, AppError> {
        Err(AppError::PermissionDenied("probeParseNoExec".into()))
    }

    async fn exec_root(&self, _script: String) -> Result<ExecOutput, AppError> {
        Err(AppError::PermissionDenied("probeParseNoExec".into()))
    }

    fn store_read_timeout(&self) -> Duration {
        self.state.apps.stores.config().read_timeout
    }

    fn store_write_timeout(&self) -> Duration {
        self.state.apps.stores.config().write_timeout
    }

    async fn store_get(&self, bucket: String, key: String) -> Result<Option<Vec<u8>>, AppError> {
        self.check_alive()?;
        self.state.apps.stores.get(&self.app_id, &bucket, &key).await
    }

    async fn store_set(
        &self,
        bucket: String,
        key: String,
        value: Vec<u8>,
        ttl_secs: Option<u32>,
    ) -> Result<(), AppError> {
        self.check_alive()?;
        self.state
            .apps
            .stores
            .set(&self.app_id, &bucket, &key, &value, ttl_secs)
            .await
    }

    async fn store_delete(&self, bucket: String, key: String) -> Result<(), AppError> {
        self.check_alive()?;
        self.state.apps.stores.delete(&self.app_id, &bucket, &key).await
    }

    async fn store_clear_bucket(&self, bucket: String) -> Result<u64, AppError> {
        self.check_alive()?;
        self.state.apps.stores.clear_bucket(&self.app_id, &bucket).await
    }

    async fn store_list(
        &self,
        bucket: String,
        prefix: Option<String>,
        limit: u32,
    ) -> Result<Vec<sbm_app_runtime::runtime::StoreEntry>, AppError> {
        self.check_alive()?;
        self.state
            .apps
            .stores
            .list(&self.app_id, &bucket, prefix.as_deref(), limit)
            .await
    }

    async fn series_append(
        &self,
        series: String,
        labels: Vec<(String, String)>,
        points: Vec<sbm_app_runtime::metrics::SeriesPoint>,
    ) -> Result<(), AppError> {
        self.check_alive()?;
        self.state
            .apps
            .stores
            .append_series(&self.app_id, &series, &labels, &points)
            .await
    }

    async fn series_query(
        &self,
        series: String,
        labels: Vec<(String, String)>,
        from_ms: u64,
        to_ms: u64,
        max_points: u32,
    ) -> Result<Vec<sbm_app_runtime::metrics::SeriesPoint>, AppError> {
        self.check_alive()?;
        self.state
            .apps
            .stores
            .query_series(
                &self.app_id,
                &series,
                &labels,
                from_ms,
                to_ms,
                max_points as usize,
            )
            .await
    }

    async fn series_delete(&self, series: String) -> Result<u64, AppError> {
        self.check_alive()?;
        self.state.apps.stores.delete_series(&self.app_id, &series).await
    }

    async fn store_usage(&self) -> Result<sbm_app_runtime::runtime::StoreUsage, AppError> {
        self.check_alive()?;
        self.state.apps.stores.usage(&self.app_id).await
    }
}

/// Dispatches a validated plugin notification to Monitor's Desk feed and,
/// when `notice.push` is true, to all configured external push channels.
pub async fn dispatch_plugin_notice(
    state: &Arc<AppState>,
    app_id: &str,
    notice: Notice,
) -> Result<(), AppError> {
    if !state.apps.notice_limiter.locked().allow(app_id, Instant::now()) {
        return Err(AppError::ResourceExhausted("rateLimited".into()));
    }
    let level = match notice.level {
        NoticeSeverity::Info => crate::api::desk::Level::Info,
        NoticeSeverity::Warning => crate::api::desk::Level::Warning,
        NoticeSeverity::Critical => crate::api::desk::Level::Critical,
    };
    let parsed_params = notice
        .params_json
        .as_deref()
        .and_then(|s| serde_json::from_str::<Value>(s).ok());
    let kind_ref = match (notice.kind.as_deref(), parsed_params.as_ref()) {
        (Some(k), Some(p)) => Some((k, p)),
        (Some(k), None) => Some((k, &Value::Null)),
        _ => None,
    };
    state
        .desk
        .notify(
            &state.db,
            level,
            crate::api::desk::Source::App(app_id.to_string()),
            &notice.subject,
            &notice.body,
            kind_ref,
        )
        .await
        .map_err(|e| AppError::Internal(e.to_string()))?;

    if notice.push {
        let message = if notice.body.is_empty() {
            notice.subject.clone()
        } else {
            format!("{}: {}", notice.subject, notice.body)
        };
        let thread = format!("app:{app_id}:{}", notice.key);
        crate::monitoring::push::push_all(
            state,
            crate::monitoring::push::Alert {
                message: &message,
                level,
                thread: &thread,
            },
        );
    }
    Ok(())
}

pub(crate) fn exec_allow_from_manifest_json(raw: &str) -> Vec<String> {
    manifest_string_list(raw, "execAllow")
}

pub(crate) fn http_allow_from_manifest_json(raw: &str) -> Vec<String> {
    manifest_string_list(raw, "httpAllow")
}

fn manifest_string_list(raw: &str, field: &str) -> Vec<String> {
    let parsed: Value = match serde_json::from_str(raw) {
        Ok(v) => v,
        Err(e) => {
            tracing::warn!("failed to parse desk app manifest JSON for {field}: {e}");
            return Vec::new();
        }
    };
    let Some(val) = parsed.get(field) else {
        return Vec::new();
    };
    match serde_json::from_value::<Vec<String>>(val.clone()) {
        Ok(list) => list,
        Err(e) => {
            tracing::warn!("invalid {field} field in desk app manifest JSON: {e}");
            Vec::new()
        }
    }
}

fn validate_utf8_stdin(bytes: &[u8]) -> Result<(), AppError> {
    std::str::from_utf8(bytes)
        .map(|_| ())
        .map_err(|_| AppError::InvalidArgument("stdin: UTF-8 text".into()))
}

fn raw_output_to_exec(out: command::RawOutput) -> Result<ExecOutput, AppError> {
    if out.cancelled {
        return Err(AppError::Cancelled);
    }
    if out.timed_out {
        return Err(AppError::DeadlineExceeded);
    }
    Ok(ExecOutput {
        status: out.exit_code.unwrap_or(-1),
        stdout: out.stdout,
        stderr: out.stderr,
    })
}

/// The `execAllow` and `settings` the installed [app_id] declares.
async fn load_declared(db: &sqlx::SqlitePool, app_id: &str) -> (Vec<String>, Vec<SettingDef>) {
    let manifest_json: Option<String> = match sqlx::query_scalar("SELECT manifest FROM desk_app_package WHERE app_id = ?")
        .bind(app_id)
        .fetch_optional(db)
        .await
    {
        Ok(row) => row,
        Err(e) => {
            tracing::warn!(app = %app_id, "failed to load desk app manifest: {e}");
            return Default::default();
        }
    };
    manifest_json.map(|m| (exec_allow_from_manifest_json(&m), super::settings::declared(&m))).unwrap_or_default()
}

fn is_sudo_auth_rejection(stderr: &[u8]) -> bool {
    let text = String::from_utf8_lossy(stderr);
    text.lines().any(|line| {
        let trimmed = line.trim_start();
        (trimmed.starts_with("sudo:")
            || trimmed.starts_with("sudo-rs:")
            || trimmed.starts_with("Sorry, try again.")
            || trimmed.starts_with("Authentication "))
            && sbm_parser::script::sudo_password_rejected(trimmed)
    })
}

/// Runs `argv[0]` directly with `argv[1..]` (never via a shell) with bounded
/// stdout/stderr capture, timeout, and optional cancellation.
async fn run_exec_argv(
    argv: &[String],
    stdin: Option<&[u8]>,
    max_output: usize,
    timeout: Duration,
    cancel: Option<&fl_pi_llm::host::Cancel>,
) -> Result<ExecOutput, AppError> {
    use tokio::process::Command;

    let Some(program) = argv.first() else {
        return Err(AppError::InvalidArgument("argv must not be empty".into()));
    };
    if let Some(bytes) = stdin {
        validate_utf8_stdin(bytes)?;
    }
    if timeout.is_zero() {
        return Err(AppError::DeadlineExceeded);
    }
    if cancel.is_some_and(|c| c.is_cancelled()) {
        return Err(AppError::Cancelled);
    }
    let mut cmd = Command::new(program);
    crate::core::child_env::minimal_exec_env(&mut cmd);
    cmd.args(&argv[1..]);
    let raw = command::run_command_raw(cmd, stdin, max_output, timeout, cancel)
        .await
        .map_err(|e| AppError::Internal(e.to_string()))?;
    raw_output_to_exec(raw)
}

/// Runs [script] as root without an interactive password prompt: directly as
/// `/bin/sh` when Monitor already runs as root, or through `sudo -n` when a
/// NOPASSWD sudoers rule exists. Returns `PermissionDenied("sudoNeedsPassword")`
/// if `sudo -n` requires a password.
async fn exec_root_unattended(
    script: &str,
    stdin: Option<&[u8]>,
    timeout: Duration,
) -> Result<ExecOutput, AppError> {
    #[cfg(not(unix))]
    {
        let _ = (script, stdin, timeout);
        return Err(AppError::Unimplemented("notUnix".into()));
    }
    #[cfg(unix)]
    {
        use tokio::process::Command;

        if let Some(bytes) = stdin {
            validate_utf8_stdin(bytes)?;
        }
        if timeout.is_zero() {
            return Err(AppError::DeadlineExceeded);
        }

        let file = crate::api::machine::PrivateScript::write(script)
            .map_err(|e| AppError::Internal(e.to_string()))?;
        let path = file.path().to_string_lossy().into_owned();
        let is_root = unsafe { libc::geteuid() == 0 };

        let cmd = if is_root {
            let mut c = Command::new("/bin/sh");
            crate::core::child_env::minimal_exec_env(&mut c);
            c.arg(&path);
            c
        } else {
            let mut c = Command::new("sudo");
            crate::core::child_env::minimal_exec_env(&mut c);
            c.args(["-n", "--", "/bin/sh", &path])
                .env("LC_ALL", "")
                .env("LC_MESSAGES", "C")
                .env("LANGUAGE", "");
            c
        };
        let raw = command::run_command_raw(cmd, stdin, MAX_OUTPUT, timeout, None)
            .await
            .map_err(|e| AppError::Internal(e.to_string()))?;
        let out = raw_output_to_exec(raw)?;
        if !is_root && out.status != 0 && is_sudo_auth_rejection(&out.stderr) {
            return Err(AppError::PermissionDenied("sudoNeedsPassword".into()));
        }
        Ok(out)
    }
}

/// Host backing background `run-watch` and `run-task` invocations:
/// allows `log`, `status`, `metrics`, `store`, bounded `exec`, unattended
/// `exec_root` (`root`/`sudo -n`), `notify`, and read-only `schedule.list-tasks`.
struct BackgroundHost {
    app_id: String,
    state: Arc<AppState>,
    exec_allow: Vec<String>,
    settings: Vec<SettingDef>,
    expected_epoch: u64,
    deadline: Instant,
}

impl BackgroundHost {
    fn check_alive(&self) -> Result<(), AppError> {
        if self.state.apps.probe_app_epoch(&self.app_id) != self.expected_epoch {
            return Err(AppError::Cancelled);
        }
        Ok(())
    }

    fn remaining_timeout(&self) -> Result<Duration, AppError> {
        let left = self.deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(AppError::DeadlineExceeded);
        }
        Ok(left)
    }
}

#[async_trait]
impl AppHost for BackgroundHost {
    fn settings(&self) -> &[SettingDef] {
        &self.settings
    }

    async fn setting(&self, key: &str, secret: bool) -> Result<Option<Value>, AppError> {
        self.check_alive()?;
        super::settings::read(&self.state, &self.app_id, key, secret).await
    }

    fn resident_key(&self) -> Option<String> {
        None
    }

    fn plugin_id(&self) -> Option<&str> {
        Some(&self.app_id)
    }

    fn metric_target(&self) -> Option<String> {
        Some("local".to_string())
    }

    fn metric_store(&self) -> Option<Arc<sbm_app_runtime::metrics::MetricStore>> {
        Some(self.state.apps.metrics.clone())
    }

    async fn on_metrics_published(
        &self,
        plugin_id: &str,
        expected_plugin_epoch: Option<u64>,
        samples: Vec<sbm_app_runtime::metrics::MetricSample>,
    ) {
        if self.check_alive().is_err() {
            return;
        }
        persist_checked(&self.state, plugin_id, expected_plugin_epoch, &samples).await;
    }

    async fn log(&self, level: wit_host::Level, message: String) {
        log_guest_message(&self.app_id, "bg log", level, message);
    }

    async fn exec(&self, script: String, stdin: Option<Vec<u8>>) -> Result<ExecOutput, AppError> {
        self.check_alive()?;
        let left = self.remaining_timeout()?;
        let stdin = stdin
            .map(String::from_utf8)
            .transpose()
            .map_err(|_| AppError::InvalidArgument("stdin: UTF-8 text".into()))?;
        let mut limits = crate::api::machine::at_least(&self.state.remote_access.exec, MAX_OUTPUT);
        limits.timeout = limits.timeout.min(left);
        let out = crate::api::exec::run_minimal(&script, stdin.as_deref(), None, &limits)
            .await
            .map_err(|e| AppError::Internal(e.to_string()))?;
        if out.timed_out {
            return Err(AppError::DeadlineExceeded);
        }
        Ok(ExecOutput {
            status: out.exit_code.unwrap_or(-1),
            stdout: out.stdout.into_bytes(),
            stderr: out.stderr.into_bytes(),
        })
    }

    fn exec_allow(&self) -> &[String] {
        &self.exec_allow
    }

    async fn exec_argv(&self, argv: Vec<String>, stdin: Option<Vec<u8>>) -> Result<ExecOutput, AppError> {
        self.check_alive()?;
        let left = self.remaining_timeout()?;
        let mut limits = crate::api::machine::at_least(&self.state.remote_access.exec, MAX_OUTPUT);
        limits.timeout = limits.timeout.min(left);
        run_exec_argv(&argv, stdin.as_deref(), limits.max_output_bytes, limits.timeout, None).await
    }

    async fn exec_root(&self, script: String) -> Result<ExecOutput, AppError> {
        self.check_alive()?;
        // Bounded by the task/watch wall budget (up to MAX_TASK_TIMEOUT_SECS)
        // rather than the 60s interactive `/exec` default so scheduled
        // maintenance (scrub/SMART) can complete within its declared timeout.
        let left = self.remaining_timeout()?;
        exec_root_unattended(&script, None, left).await
    }

    async fn exec_root_stdin(&self, script: String, stdin: Vec<u8>) -> Result<ExecOutput, AppError> {
        self.check_alive()?;
        let left = self.remaining_timeout()?;
        exec_root_unattended(&script, Some(&stdin), left).await
    }

    fn store_read_timeout(&self) -> Duration {
        self.state.apps.stores.config().read_timeout
    }

    fn store_write_timeout(&self) -> Duration {
        self.state.apps.stores.config().write_timeout
    }

    async fn store_get(&self, bucket: String, key: String) -> Result<Option<Vec<u8>>, AppError> {
        self.check_alive()?;
        self.state.apps.stores.get(&self.app_id, &bucket, &key).await
    }

    async fn store_set(
        &self,
        bucket: String,
        key: String,
        value: Vec<u8>,
        ttl_secs: Option<u32>,
    ) -> Result<(), AppError> {
        self.check_alive()?;
        self.state
            .apps
            .stores
            .set(&self.app_id, &bucket, &key, &value, ttl_secs)
            .await
    }

    async fn store_delete(&self, bucket: String, key: String) -> Result<(), AppError> {
        self.check_alive()?;
        self.state.apps.stores.delete(&self.app_id, &bucket, &key).await
    }

    async fn store_clear_bucket(&self, bucket: String) -> Result<u64, AppError> {
        self.check_alive()?;
        self.state.apps.stores.clear_bucket(&self.app_id, &bucket).await
    }

    async fn store_list(
        &self,
        bucket: String,
        prefix: Option<String>,
        limit: u32,
    ) -> Result<Vec<sbm_app_runtime::runtime::StoreEntry>, AppError> {
        self.check_alive()?;
        self.state
            .apps
            .stores
            .list(&self.app_id, &bucket, prefix.as_deref(), limit)
            .await
    }

    async fn series_append(
        &self,
        series: String,
        labels: Vec<(String, String)>,
        points: Vec<sbm_app_runtime::metrics::SeriesPoint>,
    ) -> Result<(), AppError> {
        self.check_alive()?;
        self.state
            .apps
            .stores
            .append_series(&self.app_id, &series, &labels, &points)
            .await
    }

    async fn series_query(
        &self,
        series: String,
        labels: Vec<(String, String)>,
        from_ms: u64,
        to_ms: u64,
        max_points: u32,
    ) -> Result<Vec<sbm_app_runtime::metrics::SeriesPoint>, AppError> {
        self.check_alive()?;
        self.state
            .apps
            .stores
            .query_series(&self.app_id, &series, &labels, from_ms, to_ms, max_points as usize)
            .await
    }

    async fn series_delete(&self, series: String) -> Result<u64, AppError> {
        self.check_alive()?;
        self.state.apps.stores.delete_series(&self.app_id, &series).await
    }

    async fn store_usage(&self) -> Result<sbm_app_runtime::runtime::StoreUsage, AppError> {
        self.check_alive()?;
        self.state.apps.stores.usage(&self.app_id).await
    }

    async fn notify(&self, notice: Notice) -> Result<(), AppError> {
        self.check_alive()?;
        dispatch_plugin_notice(&self.state, &self.app_id, notice).await
    }

    async fn schedule_list(&self) -> Result<Vec<TaskSchedule>, AppError> {
        self.check_alive()?;
        crate::apps::background::list_schedules(&self.state.db, &self.app_id).await
    }
}

/// Persists accepted numeric plugin samples into the plugin's own isolated
/// SQLite store while guarding against uninstall/permission-revocation races
/// via the invocation's captured `expected_plugin_epoch`.
async fn persist_checked(
    state: &Arc<AppState>,
    plugin_id: &str,
    expected_plugin_epoch: Option<u64>,
    samples: &[sbm_app_runtime::metrics::MetricSample],
) {
    let epoch_before = expected_plugin_epoch.unwrap_or_else(|| state.apps.metrics.plugin_epoch(plugin_id));
    if state.apps.metrics.plugin_epoch(plugin_id) != epoch_before {
        return;
    }
    if let Err(e) = state.apps.stores.append_metric_samples(plugin_id, samples).await {
        tracing::warn!(app = %plugin_id, "persist plugin series failed: {e:?}");
        return;
    }
    // If the plugin was removed or lost `metrics` permission while the SQLite
    // transaction ran, purge any orphaned store dir or metric rows.
    if state.apps.metrics.plugin_epoch(plugin_id) != epoch_before {
        let (installed, has_metrics) = crate::api::apps::app_metrics_state(&state.db, plugin_id).await;
        if !installed {
            state.apps.remove_plugin_store(plugin_id).await;
        } else if !has_metrics {
            let _ = state.apps.stores.delete_metric_series(plugin_id).await;
        }
    }
}

/// [e]'s code and message, as the frame gets them.
pub fn error_code(e: &AppError) -> (&'static str, String) {
    InvokeError::app_error_code(e)
}

/// Who a call is for and what it may reach.
pub struct Grant {
    pub state: Arc<AppState>,
    pub app: String,
    /// The calling account (`users.id`), used to scope resident instances.
    pub user: i64,
    /// What the admin approved for the app.
    pub permissions: Vec<String>,
    /// Allowlisted executables for `sbm:app/argv::exec` (`manifest.execAllow`).
    pub exec_allow: Vec<String>,
    /// Optional outbound HTTP allowlist (`manifest.httpAllow`).
    pub http_allow: Vec<String>,
    /// The settings it declares (`manifest.settings`).
    pub settings: Vec<SettingDef>,
    /// Whether this package carries a verified first-party signature.
    pub first_party: bool,
    /// Whether the machine may be acted on over the link the call came by
    /// (`Caller::check`), and why not.
    pub reach: Result<(), String>,
}

impl Grant {
    /// What the agent knows of the machine's own state (its web apps, their
    /// folders, the app's own folder, what it protects): for an app granted
    /// to act on the machine (`process` or `root`) over a link that may act
    /// on it; another gets nothing of it, told which of the two it lacks.
    fn knows_machine(&self) -> Result<(), AppError> {
        machine_access(&self.permissions, &self.reach)
    }
}

/// [`Grant::knows_machine`] for [permissions] over a link of [reach].
fn machine_access(permissions: &[String], reach: &Result<(), String>) -> Result<(), AppError> {
    if !permissions.iter().any(|p| p == "process" || p == "root") {
        return Err(AppError::PermissionDenied("process".into()));
    }
    reach.clone().map_err(AppError::PermissionDenied)
}

pub struct Ctx {
    grant: Grant,
    password: Option<Zeroizing<String>>,
    app_job: Option<Arc<AppJob>>,
    /// Lifecycle epoch captured when preparing the request so uninstall or
    /// replacement stops in-flight calls from recreating dirs or writing state.
    expected_epoch: u64,
    /// A lifecycle hook: the agent's own doing, with nobody waiting for it.
    hook: bool,
    /// Whether a person is there for what is theirs to change.
    attended: bool,
    /// Caller-supplied cancellation signal (e.g. an Agent mode task stop).
    cancel: Option<fl_pi_llm::host::Cancel>,
    /// The job's private files, removed automatically when `Ctx` drops.
    #[cfg(unix)]
    private: Mutex<Vec<crate::api::machine::PrivateScript>>,
}

impl Ctx {
    /// For a call ([app_job] none) or a job; [password] is sudo's, when the
    /// caller gave one.
    pub fn new(
        grant: Grant,
        password: Option<Zeroizing<String>>,
        app_job: Option<Arc<AppJob>>,
        expected_epoch: u64,
    ) -> Self {
        Self {
            grant,
            password,
            app_job,
            expected_epoch,
            hook: false,
            attended: true,
            cancel: None,
            #[cfg(unix)]
            private: Mutex::new(Vec::new()),
        }
    }

    /// For a lifecycle hook or a guard: as a call with no sudo password, its scripts
    /// bounded by the hook's own time.
    pub fn for_hook(grant: Grant, expected_epoch: u64) -> Self {
        Self { hook: true, attended: false, ..Self::new(grant, None, None, expected_epoch) }
    }

    /// For an agent's run of a command: as a call with no sudo password and an
    /// optional cancellation token from the owning agent task.
    pub fn for_agent(grant: Grant, expected_epoch: u64, cancel: Option<fl_pi_llm::host::Cancel>) -> Self {
        Self { attended: false, cancel, ..Self::new(grant, None, None, expected_epoch) }
    }

    /// The same, for [app_job]: its lines, output tracking, and cancel.
    pub fn with_job(mut self, app_job: Arc<AppJob>) -> Self {
        self.app_job = Some(app_job);
        self
    }

    fn job(&self) -> Option<&Arc<Job>> {
        self.app_job.as_ref().map(|j| &j.job)
    }

    fn check_alive(&self) -> Result<(), AppError> {
        if self.grant.state.apps.probe_app_epoch(&self.grant.app) != self.expected_epoch {
            return Err(AppError::Cancelled);
        }
        Ok(())
    }

    /// The schedule is the person's to change: a hook or an agent only reads it,
    /// as a watch or task does ([`BackgroundHost`]).
    fn attended(&self) -> Result<(), AppError> {
        if !self.attended { Err(AppError::PermissionDenied("unattended".into())) } else { Ok(()) }
    }

    pub fn expected_epoch(&self) -> u64 {
        self.expected_epoch
    }

    /// Whether this invocation has both approved `status` permission and an
    /// allowed transport link to read host-wide `core.*` / cross-plugin metrics.
    pub fn has_status_access(&self) -> bool {
        self.grant.permissions.iter().any(|p| p == "status") && self.grant.reach.is_ok()
    }

    /// Whether this invocation has approved `network` permission to load
    /// remote `https://` UI images.
    pub fn has_network_access(&self) -> bool {
        self.grant.permissions.iter().any(|p| p == "network")
    }

    fn script_timeout(&self) -> Duration {
        if self.hook {
            return HOOK_WALL;
        }
        if self.app_job.is_some() { JOB_SCRIPT_TIMEOUT } else { CALL_WALL }
    }

    fn cancel(&self) -> fl_pi_llm::host::Cancel {
        self.cancel.clone().or_else(|| self.job().map(|j| j.cancel_token())).unwrap_or_default()
    }
}

/// Writes [script] to a `0600` private file (auto-removed on drop) so secrets
/// never appear in `/proc/<pid>/cmdline` or sudo logs.
#[cfg(unix)]
pub(crate) fn private_script_invocation(
    script: &str,
) -> Result<(crate::api::machine::PrivateScript, String), AppError> {
    let file = crate::api::machine::PrivateScript::write(script)
        .map_err(|e| AppError::Internal(e.to_string()))?;
    let cmd = file.command();
    Ok((file, cmd))
}

/// Runs [script] as the account, or as root with [password] (`sudo -S`, an
/// empty one for root and `NOPASSWD`); each line to [on_line].
pub(crate) async fn streamed(
    password: Option<Zeroizing<String>>,
    script: &str,
    stdin: Option<&[u8]>,
    timeout: Duration,
    cancel: fl_pi_llm::host::Cancel,
    mut on_line: impl FnMut(Stream, String) + Send,
) -> Result<i32, AppError> {
    let (tx, mut rx) = mpsc::unbounded_channel::<(Stream, String)>();
    let run = command::run(Spec { command: script, sudo_password: password.as_deref().map(String::as_str), stdin, timeout }, tx, &cancel);
    let drain = async {
        while let Some((stream, line)) = rx.recv().await {
            on_line(stream, line);
        }
    };
    let (finished, ()) = tokio::join!(run, drain);
    let f = finished.map_err(|e| AppError::Internal(e.to_string()))?;
    if f.cancelled {
        return Err(AppError::Cancelled);
    }
    if f.timed_out {
        return Err(AppError::DeadlineExceeded);
    }
    Ok(f.exit_code.unwrap_or(-1))
}

/// Idle read timeout per chunk on streaming `http.fetch-lines` calls so a
/// stalled peer cannot pin a Monitor job slot indefinitely when `timeout_secs == 0`.
const FETCH_LINES_IDLE_TIMEOUT: Duration = Duration::from_secs(300);

/// A response's body as `http.lines` reads it.
struct ReqwestLines {
    response: reqwest::Response,
    buf: Vec<u8>,
    /// Where in [buf] the next line begins.
    read: usize,
    done: bool,
    cancel: fl_pi_llm::host::Cancel,
}

#[async_trait]
impl HttpLineStream for ReqwestLines {
    async fn next_line(&mut self) -> Result<Option<String>, AppError> {
        loop {
            if self.cancel.is_cancelled() {
                return Err(AppError::Cancelled);
            }
            let left = &self.buf[self.read..];
            if let Some(end) = left.iter().position(|b| *b == b'\n') {
                if end > MAX_LINE {
                    self.buf.clear();
                    self.read = 0;
                    self.done = true;
                    return Err(AppError::Unavailable("lineTooLong".into()));
                }
                let line = String::from_utf8_lossy(&left[..end]).trim_end_matches('\r').to_string();
                self.read += end + 1;
                return Ok(Some(line));
            }
            // Moved once for the chunk, not for each line of it.
            self.buf.drain(..std::mem::take(&mut self.read));
            if self.done {
                if self.buf.is_empty() {
                    return Ok(None);
                }
                if self.buf.len() > MAX_LINE {
                    self.buf.clear();
                    return Err(AppError::Unavailable("lineTooLong".into()));
                }
                return Ok(Some(String::from_utf8_lossy(&std::mem::take(&mut self.buf)).into_owned()));
            }
            let next_chunk = tokio::select! {
                _ = self.cancel.cancelled() => return Err(AppError::Cancelled),
                res = tokio::time::timeout(FETCH_LINES_IDLE_TIMEOUT, self.response.chunk()) => {
                    res.map_err(|_| AppError::DeadlineExceeded)?
                        .map_err(|e| AppError::Unavailable(e.without_url().to_string()))?
                }
            };
            match next_chunk {
                Some(chunk) => {
                    let first_nl = chunk.iter().position(|b| *b == b'\n');
                    let line_len = self.buf.len().saturating_add(first_nl.unwrap_or(chunk.len()));
                    if line_len > MAX_LINE {
                        self.buf.clear();
                        self.done = true;
                        return Err(AppError::Unavailable("lineTooLong".into()));
                    }
                    self.buf.extend_from_slice(&chunk);
                }
                None => self.done = true,
            }
        }
    }
}

/// DNS resolver enforcing [`sbm_app_runtime::net::HttpPolicy`] on every
/// resolved IP right before TCP connect, preventing DNS rebinding and redirect
/// SSRF to loopback, private networks, or cloud metadata endpoints.
struct PolicyDnsResolver {
    policy: Arc<sbm_app_runtime::net::HttpPolicy>,
    port: u16,
}

impl reqwest::dns::Resolve for PolicyDnsResolver {
    fn resolve(&self, name: reqwest::dns::Name) -> reqwest::dns::Resolving {
        let policy = self.policy.clone();
        let host = name.as_str().to_string();
        let port = self.port;
        Box::pin(async move {
            let addrs: Vec<std::net::SocketAddr> = tokio::net::lookup_host((host.as_str(), port))
                .await
                .map_err(|e| -> Box<dyn std::error::Error + Send + Sync> { Box::new(e) })?
                .collect();
            if addrs.is_empty() {
                return Err(Box::new(std::io::Error::new(
                    std::io::ErrorKind::NotFound,
                    format!("DNS returned no addresses for {host}"),
                )) as Box<dyn std::error::Error + Send + Sync>);
            }
            for addr in &addrs {
                if let Err(msg) = policy.check_resolved_ip(&host, port, addr.ip()) {
                    return Err(Box::new(std::io::Error::new(
                        std::io::ErrorKind::PermissionDenied,
                        msg,
                    )) as Box<dyn std::error::Error + Send + Sync>);
                }
            }
            let iter: reqwest::dns::Addrs = Box::new(addrs.into_iter());
            Ok(iter)
        })
    }
}

fn build_policy_client(policy: Arc<sbm_app_runtime::net::HttpPolicy>, port: u16) -> Result<reqwest::Client, AppError> {
    crate::utils::http::install_crypto();
    // Always disable ambient system proxies on plugin egress so an IP proxy
    // cannot bypass `PolicyDnsResolver` (SSRF) and a private proxy hostname
    // cannot be rejected by `PolicyDnsResolver`.
    reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(Duration::from_secs(10))
        .dns_resolver(Arc::new(PolicyDnsResolver { policy, port }))
        .user_agent(concat!("ServerBox-Monitor/", env!("CARGO_PKG_VERSION")))
        .build()
        .map_err(|e| AppError::Internal(e.to_string()))
}

fn http_client_for(
    http_allow: &[String],
    allow_loopback_implicit: bool,
    port: u16,
) -> Result<reqwest::Client, AppError> {
    if http_allow.is_empty() {
        if allow_loopback_implicit {
            static FIRST_PARTY_CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
            if let Some(c) = FIRST_PARTY_CLIENT.get() {
                return Ok(c.clone());
            }
            let policy = Arc::new(sbm_app_runtime::net::HttpPolicy::new(&[], true));
            let c = build_policy_client(policy, 0)?;
            return Ok(FIRST_PARTY_CLIENT.get_or_init(|| c).clone());
        }
        static STRICT_PUBLIC_CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
        if let Some(c) = STRICT_PUBLIC_CLIENT.get() {
            return Ok(c.clone());
        }
        let policy = Arc::new(sbm_app_runtime::net::HttpPolicy::new(&[], false));
        let c = build_policy_client(policy, 0)?;
        return Ok(STRICT_PUBLIC_CLIENT.get_or_init(|| c).clone());
    }
    type CacheKey = (Vec<String>, bool, u16);
    static CUSTOM_CLIENTS: OnceLock<Mutex<Vec<(CacheKey, reqwest::Client)>>> = OnceLock::new();
    let cache = CUSTOM_CLIENTS.get_or_init(|| Mutex::new(Vec::new()));
    let key: CacheKey = (http_allow.to_vec(), allow_loopback_implicit, port);
    {
        let mut entries = cache.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(pos) = entries.iter().position(|(k, _)| *k == key) {
            let entry = entries.remove(pos);
            let client = entry.1.clone();
            entries.push(entry);
            return Ok(client);
        }
    }
    let policy = Arc::new(sbm_app_runtime::net::HttpPolicy::new(http_allow, allow_loopback_implicit));
    let client = build_policy_client(policy, port)?;
    let mut entries = cache.lock().unwrap_or_else(|e| e.into_inner());
    if !entries.iter().any(|(k, _)| *k == key) {
        if entries.len() >= 16 {
            entries.remove(0);
        }
        entries.push((key, client.clone()));
    }
    Ok(client)
}

/// A GET of [url], following up to five redirects without https -> http
/// downgrade, re-checking SSRF and `httpAllow` policy on every hop, within [limit].
async fn download(
    mut url: reqwest::Url,
    limit: Duration,
    http_allow: &[String],
    allow_loopback_implicit: bool,
    cancel: &fl_pi_llm::host::Cancel,
) -> Result<reqwest::Response, AppError> {
    let policy = sbm_app_runtime::net::HttpPolicy::new(http_allow, allow_loopback_implicit);
    let deadline = Instant::now() + limit;
    for _ in 0..=5 {
        if cancel.is_cancelled() {
            return Err(AppError::Cancelled);
        }
        policy.check_url(url.as_str()).map_err(AppError::from)?;
        let was_https = url.scheme() == "https";
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(AppError::DeadlineExceeded);
        }
        let port = url.port_or_known_default().unwrap_or(0);
        let client = http_client_for(http_allow, allow_loopback_implicit, port)?;
        let response = tokio::select! {
            _ = cancel.cancelled() => return Err(AppError::Cancelled),
            res = client.get(url.clone()).timeout(left).send() => res.map_err(send_error)?,
        };
        let next = response.headers().get(reqwest::header::LOCATION).and_then(|l| l.to_str().ok());
        match next {
            Some(location) if response.status().is_redirection() => {
                let target = url
                    .join(location)
                    .ok()
                    .and_then(|u| policy.check_url(u.as_str()).ok())
                    .ok_or_else(|| AppError::PermissionDenied("redirectBlocked".into()))?;
                if was_https && target.scheme() != "https" {
                    return Err(AppError::Unavailable("redirectDowngrade".into()));
                }
                url = target;
            }
            _ => return Ok(response),
        }
    }
    Err(AppError::Unavailable("redirects".into()))
}

fn send_error(e: reqwest::Error) -> AppError {
    if e.is_timeout() {
        return AppError::DeadlineExceeded;
    }
    // Surface SSRF policy blocks from `PolicyDnsResolver` as `PermissionDenied`.
    let mut source = std::error::Error::source(&e);
    while let Some(err) = source {
        if let Some(io) = err.downcast_ref::<std::io::Error>()
            && io.kind() == std::io::ErrorKind::PermissionDenied
        {
            return AppError::PermissionDenied(io.to_string());
        }
        source = err.source();
    }
    AppError::Unavailable(e.without_url().to_string())
}

/// [r] sent under the SSRF / `httpAllow` policy, unless refused or cancelled.
async fn send(
    r: wit_http::Request,
    default_timeout: Option<Duration>,
    http_allow: &[String],
    allow_loopback_implicit: bool,
    cancel: &fl_pi_llm::host::Cancel,
) -> Result<reqwest::Response, AppError> {
    if cancel.is_cancelled() {
        return Err(AppError::Cancelled);
    }
    let policy = sbm_app_runtime::net::HttpPolicy::new(http_allow, allow_loopback_implicit);
    let url = policy
        .check_request(&r.method, &r.url, &r.headers)
        .map_err(AppError::from)?;
    let method = reqwest::Method::from_bytes(r.method.trim().to_ascii_uppercase().as_bytes())
        .map_err(|_| AppError::InvalidArgument("method".into()))?;
    let port = url.port_or_known_default().unwrap_or(0);
    let client = http_client_for(http_allow, allow_loopback_implicit, port)?;
    let mut req = client.request(method, url);
    for (k, v) in &r.headers {
        let name = reqwest::header::HeaderName::from_bytes(k.as_bytes()).map_err(|_| AppError::InvalidArgument("header".into()))?;
        let value = reqwest::header::HeaderValue::from_str(v).map_err(|_| AppError::InvalidArgument("header".into()))?;
        req = req.header(name, value);
    }
    if let Some(body) = r.body {
        req = req.body(body);
    }
    match (r.timeout_secs, default_timeout) {
        (0, Some(t)) => req = req.timeout(t),
        (0, None) => {}
        (n, _) => req = req.timeout(Duration::from_secs(n.into())),
    }
    tokio::select! {
        _ = cancel.cancelled() => Err(AppError::Cancelled),
        res = req.send() => res.map_err(send_error),
    }
}

/// [response]'s body, at most [max] bytes, responsive to [cancel].
async fn body(
    mut response: reqwest::Response,
    max: usize,
    cancel: &fl_pi_llm::host::Cancel,
) -> Result<Vec<u8>, AppError> {
    let mut out = Vec::new();
    loop {
        let chunk = tokio::select! {
            _ = cancel.cancelled() => return Err(AppError::Cancelled),
            res = response.chunk() => res.map_err(send_error)?,
        };
        let Some(chunk) = chunk else { break };
        if out.len().saturating_add(chunk.len()) > max {
            return Err(AppError::Unavailable("tooLarge".into()));
        }
        out.extend_from_slice(&chunk);
    }
    Ok(out)
}

/// Canonicalizes [path], or when it does not exist yet (`NotFound`), walks up
/// to the nearest existing ancestor, canonicalizes it, and rejoins the missing
/// tail. Returns `None` (fail closed) for dangling symlinks, non-`Normal` tail
/// components (such as `..` or `.`), empty results, or unexpected I/O errors.
fn canonicalize_or_existing_ancestor(path: &Path) -> Option<PathBuf> {
    let mut tail = Vec::new();
    let mut cursor = path;
    let anchor = loop {
        match std::fs::canonicalize(cursor) {
            Ok(canonical) => break canonical,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                // Reject `.` / `..` anywhere in a missing path before stepping
                // up so Windows `GetFullPathNameW` (inside `canonicalize`) cannot
                // collapse `missing/..` back onto an existing parent.
                if cursor.components().any(|c| matches!(c, Component::ParentDir | Component::CurDir)) {
                    return None;
                }
                // Dangling symlinks report NotFound on canonicalize; fail closed
                // because their target cannot be verified.
                if std::fs::symlink_metadata(cursor).is_ok() {
                    return None;
                }
                let Some(Component::Normal(name)) = cursor.components().next_back() else {
                    return None;
                };
                let parent = cursor.parent()?;
                tail.push(name.to_os_string());
                cursor = parent;
            }
            Err(_) => return None,
        }
    };
    let mut resolved = anchor;
    for name in tail.into_iter().rev() {
        resolved.push(name);
    }
    if resolved.as_os_str().is_empty() {
        return None;
    }
    Some(resolved)
}

#[async_trait]
impl AppHost for Ctx {
    fn resident_key(&self) -> Option<String> {
        if self.hook {
            // Isolated per app so apps sharing a wasm digest cannot share guest memory.
            Some(format!("hook\0{}", self.grant.app))
        } else if self.app_job.is_some() || self.password.is_some() || self.grant.reach.is_err() {
            None
        } else {
            Some(format!("{}\0{}", self.grant.app, self.grant.user))
        }
    }

    fn plugin_id(&self) -> Option<&str> {
        Some(&self.grant.app)
    }

    fn metric_target(&self) -> Option<String> {
        Some("local".to_string())
    }

    fn metric_store(&self) -> Option<Arc<sbm_app_runtime::metrics::MetricStore>> {
        Some(self.grant.state.apps.metrics.clone())
    }

    async fn on_metrics_published(
        &self,
        plugin_id: &str,
        expected_plugin_epoch: Option<u64>,
        samples: Vec<sbm_app_runtime::metrics::MetricSample>,
    ) {
        if self.check_alive().is_err() {
            return;
        }
        persist_checked(&self.grant.state, plugin_id, expected_plugin_epoch, &samples).await;
    }

    fn check_permission(&self, _perm: &str) -> Result<(), AppError> {
        // Gate `store`, `series`, and `settings` by transport reach too so
        // plugin-persisted state and secrets cannot be read or mutated over
        // insecure transport.
        self.grant.reach.clone().map_err(AppError::PermissionDenied)
    }

    async fn log(&self, level: wit_host::Level, message: String) {
        use wit_host::Level;
        // One line of the agent's log, never one that passes for another.
        let message: String = message.chars().filter(|c| !c.is_control()).take(MAX_LOG).collect();
        let app = &self.grant.app;
        match level {
            Level::Debug => tracing::debug!(app = %app, "app log: {message}"),
            Level::Info => tracing::info!(app = %app, "app log: {message}"),
            Level::Warn => tracing::warn!(app = %app, "app log: {message}"),
            Level::Error => tracing::error!(app = %app, "app log: {message}"),
        }
    }

    async fn exec(&self, script: String, stdin: Option<Vec<u8>>) -> Result<ExecOutput, AppError> {
        self.check_alive()?;
        let stdin = stdin.map(String::from_utf8).transpose().map_err(|_| AppError::InvalidArgument("stdin: UTF-8 text".into()))?;
        let state = self.grant.state.clone();
        // A listing (packages, kernels) is longer than `/exec`'s own cap, while
        // hooks still cap wall time via `script_timeout()`.
        let mut limits = crate::api::machine::at_least(&state.remote_access.exec, MAX_OUTPUT);
        limits.timeout = limits.timeout.min(self.script_timeout());
        let cancel = self.cancel();
        if cancel.is_cancelled() {
            return Err(AppError::Cancelled);
        }
        let out = tokio::select! {
            res = crate::api::exec::run_minimal(&script, stdin.as_deref(), None, &limits) => {
                res.map_err(|e| AppError::Internal(e.to_string()))?
            }
            _ = cancel.cancelled() => {
                return Err(AppError::Cancelled);
            }
        };
        if out.timed_out {
            return Err(AppError::DeadlineExceeded);
        }
        Ok(ExecOutput { status: out.exit_code.unwrap_or(-1), stdout: out.stdout.into_bytes(), stderr: out.stderr.into_bytes() })
    }

    fn exec_allow(&self) -> &[String] {
        &self.grant.exec_allow
    }

    async fn exec_argv(&self, argv: Vec<String>, stdin: Option<Vec<u8>>) -> Result<ExecOutput, AppError> {
        self.check_alive()?;
        let mut limits = crate::api::machine::at_least(&self.grant.state.remote_access.exec, MAX_OUTPUT);
        limits.timeout = limits.timeout.min(self.script_timeout());
        let cancel = self.cancel();
        run_exec_argv(&argv, stdin.as_deref(), limits.max_output_bytes, limits.timeout, Some(&cancel)).await
    }

    async fn exec_root(&self, script: String) -> Result<ExecOutput, AppError> {
        self.check_alive()?;
        let password = self.password.clone().ok_or_else(|| AppError::PermissionDenied("sudo".into()))?;
        #[cfg(unix)]
        let (_private, invocation) = private_script_invocation(&script)?;
        #[cfg(not(unix))]
        let invocation = script;
        let (mut stdout, mut stderr) = (Vec::new(), Vec::new());
        let status = streamed(Some(password), &invocation, None, self.script_timeout(), self.cancel(), |stream, line| {
            let buf = if stream == Stream::Out { &mut stdout } else { &mut stderr };
            if buf.len() + line.len() < MAX_OUTPUT {
                buf.extend_from_slice(line.as_bytes());
                buf.push(b'\n');
            }
        })
        .await?;
        Ok(ExecOutput { status, stdout, stderr })
    }

    async fn exec_root_stdin(&self, script: String, stdin: Vec<u8>) -> Result<ExecOutput, AppError> {
        let stdin = Zeroizing::new(stdin);
        self.check_alive()?;
        validate_utf8_stdin(&stdin)?;
        let password = self.password.clone().ok_or_else(|| AppError::PermissionDenied("sudo".into()))?;
        #[cfg(unix)]
        let (_private, invocation) = private_script_invocation(&script)?;
        #[cfg(not(unix))]
        let invocation = script;
        let cancel = self.cancel();
        let raw = command::run_raw(
            Spec {
                command: &invocation,
                sudo_password: Some(password.as_str()),
                stdin: Some(&stdin),
                timeout: self.script_timeout(),
            },
            MAX_OUTPUT,
            &cancel,
        )
        .await
        .map_err(|e| AppError::Internal(e.to_string()))?;
        let sudo_command_started = raw.sudo_command_started;
        let out = raw_output_to_exec(raw)?;
        #[cfg(unix)]
        let is_root = unsafe { libc::geteuid() == 0 };
        #[cfg(not(unix))]
        let is_root = false;
        if !is_root && out.status != 0 && !sudo_command_started && is_sudo_auth_rejection(&out.stderr) {
            return Err(AppError::PermissionDenied("sudo".into()));
        }
        Ok(out)
    }

    fn store_read_timeout(&self) -> Duration {
        self.grant.state.apps.stores.config().read_timeout
    }

    fn store_write_timeout(&self) -> Duration {
        self.grant.state.apps.stores.config().write_timeout
    }

    async fn store_get(&self, bucket: String, key: String) -> Result<Option<Vec<u8>>, AppError> {
        self.check_alive()?;
        self.grant
            .state
            .apps
            .stores
            .get(&self.grant.app, &bucket, &key)
            .await
    }

    async fn store_set(
        &self,
        bucket: String,
        key: String,
        value: Vec<u8>,
        ttl_secs: Option<u32>,
    ) -> Result<(), AppError> {
        self.check_alive()?;
        self.grant
            .state
            .apps
            .stores
            .set(&self.grant.app, &bucket, &key, &value, ttl_secs)
            .await
    }

    async fn store_delete(&self, bucket: String, key: String) -> Result<(), AppError> {
        self.check_alive()?;
        self.grant
            .state
            .apps
            .stores
            .delete(&self.grant.app, &bucket, &key)
            .await
    }

    async fn store_clear_bucket(&self, bucket: String) -> Result<u64, AppError> {
        self.check_alive()?;
        self.grant
            .state
            .apps
            .stores
            .clear_bucket(&self.grant.app, &bucket)
            .await
    }

    async fn store_list(
        &self,
        bucket: String,
        prefix: Option<String>,
        limit: u32,
    ) -> Result<Vec<sbm_app_runtime::runtime::StoreEntry>, AppError> {
        self.check_alive()?;
        self.grant
            .state
            .apps
            .stores
            .list(&self.grant.app, &bucket, prefix.as_deref(), limit)
            .await
    }

    async fn series_append(
        &self,
        series: String,
        labels: Vec<(String, String)>,
        points: Vec<sbm_app_runtime::metrics::SeriesPoint>,
    ) -> Result<(), AppError> {
        self.check_alive()?;
        self.grant
            .state
            .apps
            .stores
            .append_series(&self.grant.app, &series, &labels, &points)
            .await
    }

    async fn series_query(
        &self,
        series: String,
        labels: Vec<(String, String)>,
        from_ms: u64,
        to_ms: u64,
        max_points: u32,
    ) -> Result<Vec<sbm_app_runtime::metrics::SeriesPoint>, AppError> {
        self.check_alive()?;
        self.grant
            .state
            .apps
            .stores
            .query_series(
                &self.grant.app,
                &series,
                &labels,
                from_ms,
                to_ms,
                max_points as usize,
            )
            .await
    }

    async fn series_delete(&self, series: String) -> Result<u64, AppError> {
        self.check_alive()?;
        self.grant
            .state
            .apps
            .stores
            .delete_series(&self.grant.app, &series)
            .await
    }

    async fn store_usage(&self) -> Result<sbm_app_runtime::runtime::StoreUsage, AppError> {
        self.check_alive()?;
        self.grant.state.apps.stores.usage(&self.grant.app).await
    }

    async fn home(&self) -> Option<String> {
        if self.grant.knows_machine().is_err() {
            return None;
        }
        std::env::var("HOME").ok()
    }

    async fn data_dir(&self) -> Result<String, AppError> {
        self.grant.knows_machine()?;
        self.check_alive()?;
        let (apps, app, epoch) = (self.grant.state.apps.clone(), self.grant.app.clone(), self.expected_epoch);
        let dir = tokio::task::spawn_blocking(move || apps.data_dir_if_epoch(&app, epoch))
            .await
            .map_err(|e| AppError::Internal(e.to_string()))?
            .map_err(|e| AppError::Internal(e.to_string()))?;
        dir.map(|d| d.to_string_lossy().into_owned()).ok_or(AppError::Cancelled)
    }

    fn settings(&self) -> &[SettingDef] {
        &self.grant.settings
    }

    async fn setting(&self, key: &str, secret: bool) -> Result<Option<Value>, AppError> {
        self.grant.reach.clone().map_err(AppError::PermissionDenied)?;
        self.check_alive()?;
        super::settings::read(&self.grant.state, &self.grant.app, key, secret).await
    }

    fn http_allow(&self) -> &[String] {
        &self.grant.http_allow
    }

    fn allow_implicit_loopback(&self) -> bool {
        self.grant.http_allow.is_empty()
            && self.grant.first_party
            && self
                .grant
                .permissions
                .iter()
                .any(|p| p == "process" || p == "root")
    }

    async fn http_fetch(&self, request: wit_http::Request) -> Result<wit_http::Response, AppError> {
        self.check_alive()?;
        let cancel = self.cancel();
        let response = send(
            request,
            Some(FETCH_TIMEOUT),
            &self.grant.http_allow,
            self.allow_implicit_loopback(),
            &cancel,
        )
        .await?;
        let status = response.status().as_u16();
        Ok(wit_http::Response { status, body: body(response, MAX_FETCH, &cancel).await? })
    }

    async fn http_fetch_lines(&self, request: wit_http::Request) -> Result<(u16, HttpLines), AppError> {
        self.check_alive()?;
        let cancel = self.cancel();
        let response = send(
            request,
            None,
            &self.grant.http_allow,
            self.allow_implicit_loopback(),
            &cancel,
        )
        .await?;
        let status = response.status().as_u16();
        Ok((status, HttpLines::new(ReqwestLines { response, buf: Vec::new(), read: 0, done: false, cancel })))
    }

    async fn http_download(&self, url: String, sha256: String, name: String) -> Result<String, AppError> {
        use sha2::{Digest, Sha256};
        use std::sync::atomic::{AtomicU64, Ordering};
        use tokio::io::AsyncWriteExt;

        let plain = |s: &str| !s.is_empty() && s.len() <= 128 && s.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-')) && !s.starts_with('.');
        if !plain(&name) {
            return Err(AppError::InvalidArgument("name".into()));
        }
        if sha256.len() != 64 || !sha256.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)) {
            return Err(AppError::InvalidArgument("sha256".into()));
        }
        // The file lands in, and its path names, the app's own folder.
        self.grant.knows_machine()?;
        self.check_alive()?;
        let cancel = self.cancel();
        let policy = sbm_app_runtime::net::HttpPolicy::new(
            &self.grant.http_allow,
            self.allow_implicit_loopback(),
        );
        let parsed_url = policy.check_url(&url).map_err(AppError::from)?;
        let mut response = download(
            parsed_url,
            Duration::from_secs(600),
            &self.grant.http_allow,
            self.allow_implicit_loopback(),
            &cancel,
        )
        .await?;
        if !response.status().is_success() {
            return Err(AppError::Unavailable(format!("HTTP {}", response.status().as_u16())));
        }
        if response.content_length().is_some_and(|len| len > MAX_DOWNLOAD as u64) {
            return Err(AppError::Unavailable("tooLarge".into()));
        }
        let (apps, app, epoch) = (self.grant.state.apps.clone(), self.grant.app.clone(), self.expected_epoch);
        let dir = tokio::task::spawn_blocking(move || apps.data_dir_if_epoch(&app, epoch))
            .await
            .map_err(|e| AppError::Internal(e.to_string()))?
            .map_err(|e| AppError::Internal(e.to_string()))?
            .ok_or(AppError::Cancelled)?;

        static DOWNLOAD_SEQ: AtomicU64 = AtomicU64::new(1);
        let seq = DOWNLOAD_SEQ.fetch_add(1, Ordering::Relaxed);
        let part = dir.join(format!(".{name}.part.{}.{seq}", std::process::id()));
        let path = dir.join(&name);

        struct RemoveOnDrop(Option<std::path::PathBuf>);
        impl Drop for RemoveOnDrop {
            fn drop(&mut self) {
                if let Some(p) = self.0.take() {
                    let _ = std::fs::remove_file(p);
                }
            }
        }
        let mut part_guard = RemoveOnDrop(Some(part.clone()));

        let mut opts = tokio::fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            opts.mode(0o600);
        }
        let mut file = opts.open(&part).await.map_err(|e| AppError::Internal(e.to_string()))?;
        let mut hasher = Sha256::new();
        let mut written: usize = 0;
        loop {
            let chunk = tokio::select! {
                _ = cancel.cancelled() => return Err(AppError::Cancelled),
                res = response.chunk() => res.map_err(send_error)?,
            };
            let Some(chunk) = chunk else { break };
            written = written.saturating_add(chunk.len());
            if written > MAX_DOWNLOAD {
                return Err(AppError::Unavailable("tooLarge".into()));
            }
            hasher.update(&chunk);
            file.write_all(&chunk).await.map_err(|e| AppError::Internal(e.to_string()))?;
        }
        file.sync_all().await.map_err(|e| AppError::Internal(e.to_string()))?;
        drop(file);
        let digest = hex::encode(hasher.finalize());
        if digest != sha256 {
            return Err(AppError::FailedPrecondition(format!("sha256 {digest}")));
        }
        self.check_alive()?;
        tokio::fs::rename(&part, &path).await.map_err(|e| AppError::Internal(e.to_string()))?;
        part_guard.0 = None;
        Ok(path.to_string_lossy().into_owned())
    }

    async fn agent_holds_state(&self, path: String) -> bool {
        if self.grant.knows_machine().is_err() {
            return true;
        }
        // Fail closed when canonicalization fails so suspicious or unreadable
        // paths cannot bypass protected-root checks.
        let Ok(Some(canonical)) = tokio::task::spawn_blocking(move || canonicalize_or_existing_ancestor(Path::new(&path))).await else {
            return true;
        };
        self.grant.state.remote_access.fs.roots.check_mutable(&canonical).is_err()
    }

    async fn agent_web_apps(&self) -> Vec<wit_agent::WebApp> {
        if self.grant.knows_machine().is_err() {
            return Vec::new();
        }
        let state = self.grant.state.clone();
        let rows = crate::stacks::store::all(&state.db).await.unwrap_or_default();
        rows.into_iter()
            .filter(|r| r.state == "installed")
            .filter_map(|r| {
                let package = state.stacks.package(&r.id)?;
                let port = package.manifest.web_port(&r.settings)?;
                Some(wit_agent::WebApp { id: r.id, title: package.manifest.title.clone().into_iter().collect(), port })
            })
            .collect()
    }

    async fn agent_shared_dir(&self) -> String {
        if self.grant.knows_machine().is_err() {
            return String::new();
        }
        self.grant.state.stacks.shared().to_string_lossy().into_owned()
    }

    async fn agent_stacks(&self) -> Vec<wit_agent::StackState> {
        if self.grant.knows_machine().is_err() {
            return Vec::new();
        }
        let state = self.grant.state.clone();
        let rows = crate::stacks::store::all(&state.db).await.unwrap_or_default();
        rows.into_iter()
            .map(|r| {
                let llm_port = state
                    .stacks
                    .package(&r.id)
                    .and_then(|p| p.manifest.llm.as_ref().and_then(|llm| r.settings.get(&llm.port)).and_then(Value::as_u64))
                    .and_then(|p| u16::try_from(p).ok());
                let health = state.stacks.health(&r.id).and_then(|h| serde_json::to_value(h.state).ok()).and_then(|v| v.as_str().map(str::to_string));
                wit_agent::StackState { id: r.id, state: r.state, stopped: r.stopped, health, llm_port }
            })
            .collect()
    }

    async fn agent_models_changed(&self) {
        if self.grant.knows_machine().is_err() {
            return;
        }
        crate::inference::refresh_providers(&self.grant.state);
    }

    async fn agent_providers(&self) -> Result<Vec<wit_agent::Provider>, AppError> {
        let all = self.grant.state.agent.addressed_providers().await.map_err(|e| AppError::Internal(e.to_string()))?;
        Ok(all
            .into_iter()
            .map(|(p, models)| wit_agent::Provider { id: p.id, name: p.name, api: p.api, base_url: p.base_url, models })
            .collect())
    }

    async fn agent_endpoint(&self, id: String) -> Result<Option<wit_agent::Address>, AppError> {
        let found = self.grant.state.agent.endpoint(&id).await.map_err(|e| AppError::Internal(e.to_string()))?;
        Ok(found.map(|(p, key)| wit_agent::Address { api: p.api, base_url: p.base_url, key }))
    }

    async fn agent_stack_leftovers(&self) -> Vec<(String, String)> {
        if self.grant.knows_machine().is_err() {
            return Vec::new();
        }
        let state = self.grant.state.clone();
        let installed: Vec<String> = crate::stacks::store::all(&state.db).await.map(|rows| rows.into_iter().map(|r| r.id).collect()).unwrap_or_default();
        state.stacks.leftovers(&installed).into_iter().map(|(id, path)| (id, path.to_string_lossy().into_owned())).collect()
    }

    async fn job_line(&self, text: String) {
        if let Some(app_job) = &self.app_job {
            app_job.record_output(text);
        }
    }

    async fn job_run_root(&self, script: String) -> Result<i32, AppError> {
        self.check_alive()?;
        let app_job = self.app_job.clone().ok_or_else(|| AppError::FailedPrecondition("notAJob".into()))?;
        let password = self.password.clone().ok_or_else(|| AppError::PermissionDenied("sudo".into()))?;
        #[cfg(unix)]
        let (_private, invocation) = private_script_invocation(&script)?;
        #[cfg(not(unix))]
        let invocation = script;
        app_job.job.push("# [root script]");
        streamed(Some(password), &invocation, None, JOB_SCRIPT_TIMEOUT, app_job.job.cancel_token(), |_, line| app_job.record_output(line)).await
    }

    async fn job_run(&self, script: String) -> Result<i32, AppError> {
        self.check_alive()?;
        let app_job = self.app_job.clone().ok_or_else(|| AppError::FailedPrecondition("notAJob".into()))?;
        app_job.job.push("# [script]");
        streamed(None, &script, None, JOB_SCRIPT_TIMEOUT, app_job.job.cancel_token(), |_, line| app_job.record_output(line)).await
    }

    async fn job_private_file(&self, contents: Vec<u8>) -> Result<String, AppError> {
        self.check_alive()?;
        if self.app_job.is_none() {
            return Err(AppError::FailedPrecondition("notAJob".into()));
        }
        if contents.len() > MAX_PRIVATE_FILE {
            return Err(AppError::InvalidArgument("tooLarge".into()));
        }
        #[cfg(unix)]
        {
            let mut private = self.private.locked();
            if private.len() >= MAX_PRIVATE_FILES {
                return Err(AppError::ResourceExhausted("tooMany".into()));
            }
            let text = String::from_utf8(contents).map_err(|_| AppError::InvalidArgument("utf8".into()))?;
            let file = crate::api::machine::PrivateScript::write(&text).map_err(|e| AppError::Internal(e.to_string()))?;
            let path = file.path().to_string_lossy().into_owned();
            private.push(file);
            Ok(path)
        }
        #[cfg(not(unix))]
        {
            let _ = contents;
            Err(AppError::Unimplemented("notUnix".into()))
        }
    }

    async fn notify(&self, notice: Notice) -> Result<(), AppError> {
        self.check_alive()?;
        dispatch_plugin_notice(&self.grant.state, &self.grant.app, notice).await
    }

    async fn schedule_list(&self) -> Result<Vec<TaskSchedule>, AppError> {
        crate::apps::background::list_schedules(&self.grant.state.db, &self.grant.app).await
    }

    async fn schedule_set(
        &self,
        task_id: String,
        cadence: Option<TaskCadence>,
    ) -> Result<Vec<TaskSchedule>, AppError> {
        self.attended()?;
        self.check_alive()?;
        crate::apps::background::set_schedule(
            &self.grant.state,
            &self.grant.app,
            &task_id,
            cadence,
        )
        .await
    }

    async fn schedule_run_now(&self, task_id: String) -> Result<(), AppError> {
        self.attended()?;
        self.check_alive()?;
        crate::apps::background::run_task_now(&self.grant.state, &self.grant.app, &task_id).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_core_module_is_told_apart_from_a_component_by_its_header() {
        assert!(is_core_module(b"\0asm\x01\x00\x00\x00rest"));
        assert!(!is_core_module(b"\0asm\x0d\x00\x01\x00rest"));
        assert!(!is_core_module(b"\0asm"));
        assert!(!is_core_module(b"not wasm at all"));
    }

    #[test]
    fn machine_access_reports_the_missing_permission_or_the_link() {
        let perms = |p: &[&str]| p.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let denied = |r: Result<(), AppError>| match r {
            Err(AppError::PermissionDenied(why)) => why,
            other => panic!("{other:?}"),
        };
        assert!(machine_access(&perms(&["process"]), &Ok(())).is_ok());
        assert!(machine_access(&perms(&["root"]), &Ok(())).is_ok());
        assert_eq!(denied(machine_access(&perms(&["network"]), &Ok(()))), "process");
        assert_eq!(denied(machine_access(&perms(&["process"]), &Err("insecureLink".into()))), "insecureLink");
    }

    #[test]
    fn canonicalize_or_existing_ancestor_resolves_missing_tail_and_fails_closed() {
        let tmp = tempfile::tempdir().unwrap();
        let real = tmp.path().join("real");
        std::fs::create_dir(&real).unwrap();
        let real_canon = std::fs::canonicalize(&real).unwrap();

        #[cfg(unix)]
        {
            let link = tmp.path().join("link");
            std::os::unix::fs::symlink(&real, &link).unwrap();
            let resolved = canonicalize_or_existing_ancestor(&link.join("missing/child")).unwrap();
            assert_eq!(resolved, real_canon.join("missing/child"));

            let dangling = tmp.path().join("dangling");
            std::os::unix::fs::symlink(tmp.path().join("nope"), &dangling).unwrap();
            assert!(canonicalize_or_existing_ancestor(&dangling).is_none());
            assert!(canonicalize_or_existing_ancestor(&dangling.join("child")).is_none());
        }

        let traversal = tmp.path().join("missing").join("..").join("other");
        assert!(canonicalize_or_existing_ancestor(&traversal).is_none());
        assert_eq!(canonicalize_or_existing_ancestor(&real).unwrap(), real_canon);
    }
}
