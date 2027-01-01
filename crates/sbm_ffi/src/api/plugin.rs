//! Flutter Rust Bridge bindings for the unified WebAssembly Component Model
//! plugin runtime (`sbm_app_runtime`).

use std::path::PathBuf;
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use async_trait::async_trait;
use flutter_rust_bridge::{frb, DartFnFuture};
use sbm_app_runtime::background::{TaskCadence, TaskSchedule};
use sbm_app_runtime::engine::shared_engine;
use sbm_app_runtime::breaker::{FaultKind, Tripped};
use sbm_app_runtime::commands::{CommandCall, CommandContext, CommandDef, CommandError, CommandTarget, tool_name};
use sbm_app_runtime::guards::{GuardDef, GuardKind, GuardedAction, Objection, OnFailure, PowerAction, TargetAction};
use sbm_app_runtime::hooks::{
    DisconnectReason, HookEvent, HookKind, ServerErrorKind, ServerEvent, TargetChange, VersionChange,
};
use sbm_app_runtime::manager::{
    CommandFailure, ExpectedApproval, ExpectedInstallState, InvocationPolicy, InvokeFailure, ManagerError, PackagePreview, PluginEvent, PluginManager,
    PluginSnapshot,
};
use sbm_app_runtime::metrics::{MetricSample, MetricStore, MetricValue, SeriesPoint};
use sbm_app_runtime::package::{Host, HostVersion, PackageError, localized_text};
use sbm_app_runtime::probes::{
    CompiledSshBatch, MAX_CMD_OUTPUT_BYTES, MIN_PROBE_TIMEOUT_MS, ProbeCmdOutput, ProbePayload,
    ProbePlan, ProbeSource, compile_ssh_batch, monotonic_ms, parse_ssh_batch_output,
    read_files_local,
};
use sbm_app_runtime::revocation::Revocations;
use sbm_app_runtime::settings::{MAX_TEXT_CHARS, SettingDef, SettingError, SettingKind, SettingValue};
use sbm_app_runtime::runtime::{
    wit, AppError, AppHost, ExecOutput, ExportKind, ExportedMethod, InvokeError, StoreEntry,
    StoreUsage,
};
use sbm_app_runtime::ui::{
    parse_ui_action_result, parse_ui_action_result_str, parse_ui_spec, parse_ui_spec_str,
    parse_ui_tree, parse_ui_tree_str, validate_card_tree, validate_spec_image_permissions,
    validate_spec_metric_permissions, validate_tree_image_permissions,
    validate_tree_metric_permissions,
};
use tokio::sync::{broadcast, watch, Mutex};

const DEV_WATCH_INTERVAL: Duration = Duration::from_millis(600);

struct RuntimeSlot {
    manager: Arc<PluginManager>,
    _watcher_stop: watch::Sender<bool>,
}

static RUNTIME: OnceLock<Mutex<Option<RuntimeSlot>>> = OnceLock::new();
static SHARED_METRICS: OnceLock<Arc<MetricStore>> = OnceLock::new();
/// This app, as [`plugin_init`] was told.
static HOST: OnceLock<Host> = OnceLock::new();

fn slot_lock() -> &'static Mutex<Option<RuntimeSlot>> {
    RUNTIME.get_or_init(|| Mutex::new(None))
}

fn shared_metrics() -> Arc<MetricStore> {
    SHARED_METRICS
        .get_or_init(|| Arc::new(MetricStore::new()))
        .clone()
}

async fn get_manager() -> Result<Arc<PluginManager>, PluginBridgeError> {
    let guard = slot_lock().lock().await;
    guard
        .as_ref()
        .map(|s| s.manager.clone())
        .ok_or(PluginBridgeError::NotInitialized)
}

/// Typed FFI error enum so Dart branches exhaustively without string matching.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PluginBridgeError {
    NotInitialized,
    PackageTooLarge,
    InvalidArchive { detail: String },
    UnsafePath { path: String },
    DuplicateEntry { path: String },
    MissingFile { name: String },
    InvalidManifest { detail: String },
    UnsupportedKind { kind: String },
    UnsupportedApi { version: u32 },
    /// The package runs on this app from [min] to [max], and it is [current].
    HostVersion { current: String, min: Option<String>, max: Option<String> },
    BadSignature,
    ReservedPublisher,
    PublisherChanged,
    /// Not signed with the key [publisher]'s installed plugins are.
    PublisherKeyChanged { publisher: String },
    /// ServerBox withdrew this version.
    Revoked { reason: String },
    IdMismatch { expected: String, actual: String },
    CompileFailed { detail: String },
    NotFound { id: String },
    Disabled { id: String },
    UnknownMethod { method: String },
    InvalidArguments { detail: String },
    PermissionDenied { permission: String },
    AppError { code: String, message: String },
    Trap { detail: String },
    DeadlineExceeded,
    Cancelled,
    InvalidUiTree { detail: String },
    PermissionsChanged,
    Superseded { id: String },
    Io { detail: String },
}

impl From<PackageError> for PluginBridgeError {
    fn from(e: PackageError) -> Self {
        match e {
            PackageError::TooLarge => Self::PackageTooLarge,
            PackageError::InvalidArchive(detail) => Self::InvalidArchive { detail },
            PackageError::UnsafePath(path) => Self::UnsafePath { path },
            PackageError::DuplicateEntry(path) => Self::DuplicateEntry { path },
            PackageError::MissingFile(name) => Self::MissingFile { name: name.to_string() },
            PackageError::InvalidManifest(detail) => Self::InvalidManifest { detail },
            PackageError::UnsupportedKind(kind) => Self::UnsupportedKind { kind },
            PackageError::UnsupportedHost(host) => Self::InvalidManifest {
                detail: format!("package does not support host `{host}`"),
            },
            PackageError::HostVersion { host, min, max } => Self::HostVersion {
                current: host.version.to_string(),
                min: min.map(|v| v.to_string()),
                max: max.map(|v| v.to_string()),
            },
            PackageError::UnsupportedApi(version) => Self::UnsupportedApi { version },
            PackageError::BadSignature => Self::BadSignature,
            PackageError::ReservedPublisher => Self::ReservedPublisher,
            PackageError::Io(e) => Self::Io { detail: e.to_string() },
        }
    }
}

impl From<ManagerError> for PluginBridgeError {
    fn from(e: ManagerError) -> Self {
        match e {
            ManagerError::Package(p) => p.into(),
            ManagerError::Compile(detail) => Self::CompileFailed { detail },
            ManagerError::NotFound(id) => Self::NotFound { id },
            ManagerError::Disabled(id) => Self::Disabled { id },
            ManagerError::IdMismatch { expected, actual } => Self::IdMismatch { expected, actual },
            ManagerError::PublisherChanged => Self::PublisherChanged,
            ManagerError::PublisherKeyChanged { publisher } => Self::PublisherKeyChanged { publisher },
            ManagerError::Revoked { reason } => Self::Revoked { reason },
            ManagerError::PermissionsChanged => Self::PermissionsChanged,
            ManagerError::Superseded(id) => Self::Superseded { id },
            ManagerError::Io(e) => Self::Io { detail: e.to_string() },
        }
    }
}

impl From<InvokeFailure> for PluginBridgeError {
    fn from(f: InvokeFailure) -> Self {
        match f {
            InvokeFailure::Manager(m) => m.into(),
            InvokeFailure::Invoke(i) => match i {
                InvokeError::UnknownMethod => Self::UnknownMethod { method: String::new() },
                InvokeError::InvalidArguments(detail) => Self::InvalidArguments { detail },
                InvokeError::App(AppError::PermissionDenied(permission)) => {
                    Self::PermissionDenied { permission }
                }
                InvokeError::App(app_err) => {
                    let (code, message) = InvokeError::app_error_code(&app_err);
                    Self::AppError { code: code.to_string(), message }
                }
                InvokeError::Trap(detail) => Self::Trap { detail },
                InvokeError::CpuLimitExceeded | InvokeError::DeadlineExceeded => {
                    Self::DeadlineExceeded
                }
                InvokeError::Cancelled => Self::Cancelled,
            },
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PluginExportKind {
    Api,
    Job,
    Ui,
    Hook,
    Probe,
    Background,
    Command,
    Guard,
}

impl From<ExportKind> for PluginExportKind {
    fn from(k: ExportKind) -> Self {
        match k {
            ExportKind::Api => Self::Api,
            ExportKind::Job => Self::Job,
            ExportKind::Ui => Self::Ui,
            ExportKind::Hook => Self::Hook,
            ExportKind::Probe => Self::Probe,
            ExportKind::Background => Self::Background,
            ExportKind::Command => Self::Command,
            ExportKind::Guard => Self::Guard,
        }
    }
}

impl From<PluginExportKind> for ExportKind {
    fn from(k: PluginExportKind) -> Self {
        match k {
            PluginExportKind::Api => Self::Api,
            PluginExportKind::Job => Self::Job,
            PluginExportKind::Ui => Self::Ui,
            PluginExportKind::Hook => Self::Hook,
            PluginExportKind::Probe => Self::Probe,
            PluginExportKind::Background => Self::Background,
            PluginExportKind::Command => Self::Command,
            PluginExportKind::Guard => Self::Guard,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginMethodInfo {
    pub kind: PluginExportKind,
    pub name: String,
    pub params: Vec<String>,
}

impl From<ExportedMethod> for PluginMethodInfo {
    fn from(m: ExportedMethod) -> Self {
        Self { kind: m.kind.into(), name: m.name, params: m.params }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginPreview {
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
    pub exec_allow: Vec<String>,
    pub http_allow: Vec<String>,
    pub os: Vec<String>,
    pub card_slot: Option<String>,
    pub signer: Option<String>,
    /// Fingerprint of the publisher's own key, when it signed the package.
    pub publisher_key: Option<String>,
    /// Pre-action guard metadata when declared in `manifest.json`.
    pub guards: Option<PluginGuardInfo>,
    pub has_web_ui: bool,
}

impl From<GuardDef> for PluginGuardInfo {
    fn from(g: GuardDef) -> Self {
        Self {
            actions: g.actions.into_iter().map(|a| a.as_str().to_string()).collect(),
            fail_closed: g.on_failure == OnFailure::Deny,
            timeout_ms: g.timeout_ms,
        }
    }
}

impl From<PackagePreview> for PluginPreview {
    fn from(p: PackagePreview) -> Self {
        Self {
            id: p.id,
            version: p.version,
            title: p.title,
            description: p.description,
            glyph: p.glyph,
            tone: p.tone,
            icon: p.icon,
            icon_bytes: p.icon_bytes,
            icon_mime: p.icon_mime,
            permissions: p.permissions,
            exec_allow: p.exec_allow,
            http_allow: p.http_allow,
            os: p.os,
            card_slot: p.card_slot,
            signer: p.signer,
            publisher_key: p.publisher_key,
            guards: p.guards.map(Into::into),
            has_web_ui: p.has_web_ui,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PluginHookKind {
    ServerConnected,
    ServerStatus,
    ServerDisconnected,
    ServerError,
    ServerAdded,
    ServerRemoved,
    SessionOpened,
    SessionClosed,
    CommandFinished,
    TransferFinished,
    ContainerChanged,
    StackChanged,
    AlertFiring,
    AlertResolved,
    AppForeground,
    AppBackground,
    PluginEnabled,
    PluginUpdated,
    PluginDisabling,
    SettingsChanged,
    MetricsChanged,
}

impl From<HookKind> for PluginHookKind {
    fn from(k: HookKind) -> Self {
        match k {
            HookKind::ServerConnected => Self::ServerConnected,
            HookKind::ServerStatus => Self::ServerStatus,
            HookKind::ServerDisconnected => Self::ServerDisconnected,
            HookKind::ServerError => Self::ServerError,
            HookKind::ServerAdded => Self::ServerAdded,
            HookKind::ServerRemoved => Self::ServerRemoved,
            HookKind::SessionOpened => Self::SessionOpened,
            HookKind::SessionClosed => Self::SessionClosed,
            HookKind::CommandFinished => Self::CommandFinished,
            HookKind::TransferFinished => Self::TransferFinished,
            HookKind::ContainerChanged => Self::ContainerChanged,
            HookKind::StackChanged => Self::StackChanged,
            HookKind::AlertFiring => Self::AlertFiring,
            HookKind::AlertResolved => Self::AlertResolved,
            HookKind::AppForeground => Self::AppForeground,
            HookKind::AppBackground => Self::AppBackground,
            HookKind::PluginEnabled => Self::PluginEnabled,
            HookKind::PluginUpdated => Self::PluginUpdated,
            HookKind::PluginDisabling => Self::PluginDisabling,
            HookKind::SettingsChanged => Self::SettingsChanged,
            HookKind::MetricsChanged => Self::MetricsChanged,
        }
    }
}

/// Why a server that was answering no longer is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PluginDisconnectReason {
    /// Closed by the person or the app.
    Closed,
    /// Its configuration changed.
    Edited,
    /// It stopped answering.
    Failed,
}

impl From<PluginDisconnectReason> for DisconnectReason {
    fn from(r: PluginDisconnectReason) -> Self {
        match r {
            PluginDisconnectReason::Closed => Self::Closed,
            PluginDisconnectReason::Edited => Self::Edited,
            PluginDisconnectReason::Failed => Self::Failed,
        }
    }
}

/// What kept a server from being reached or read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PluginServerErrorKind {
    Unreachable,
    Authentication,
    Verification,
    Interaction,
    Configuration,
    Status,
}

impl From<PluginServerErrorKind> for ServerErrorKind {
    fn from(k: PluginServerErrorKind) -> Self {
        match k {
            PluginServerErrorKind::Unreachable => Self::Unreachable,
            PluginServerErrorKind::Authentication => Self::Authentication,
            PluginServerErrorKind::Verification => Self::Verification,
            PluginServerErrorKind::Interaction => Self::Interaction,
            PluginServerErrorKind::Configuration => Self::Configuration,
            PluginServerErrorKind::Status => Self::Status,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PluginHookEvent {
    ServerConnected { server_id: String, transport: String },
    ServerStatus { server_id: String, transport: String },
    ServerDisconnected { server_id: String, reason: PluginDisconnectReason },
    ServerError { server_id: String, error: PluginServerErrorKind },
    ServerAdded { server_id: String },
    ServerRemoved { server_id: String },
    /// No [server_id] for a shell on this device.
    SessionOpened { server_id: Option<String> },
    SessionClosed { server_id: Option<String> },
    CommandFinished { server_id: Option<String>, exit_code: Option<i32>, duration_ms: Option<u32> },
    TransferFinished { from_server: Option<String>, to_server: Option<String>, directory: bool, ok: bool },
    ContainerChanged { server_id: String, target: String, action: String, ok: bool },
    AppForeground,
    AppBackground,
    PluginEnabled { version: String },
    PluginUpdated { previous: String, version: String },
    PluginDisabling { version: String },
    SettingsChanged { keys: Vec<String> },
}

impl From<PluginHookEvent> for HookEvent {
    fn from(e: PluginHookEvent) -> Self {
        match e {
            PluginHookEvent::ServerConnected { server_id, transport } => {
                Self::ServerConnected(ServerEvent { server_id, transport })
            }
            PluginHookEvent::ServerStatus { server_id, transport } => {
                Self::ServerStatus(ServerEvent { server_id, transport })
            }
            PluginHookEvent::ServerDisconnected { server_id, reason } => {
                Self::ServerDisconnected { server_id, reason: reason.into() }
            }
            PluginHookEvent::ServerError { server_id, error } => {
                Self::ServerError { server_id, error: error.into() }
            }
            PluginHookEvent::ServerAdded { server_id } => Self::ServerAdded { server_id },
            PluginHookEvent::ServerRemoved { server_id } => Self::ServerRemoved { server_id },
            PluginHookEvent::SessionOpened { server_id } => Self::SessionOpened { server_id },
            PluginHookEvent::SessionClosed { server_id } => Self::SessionClosed { server_id },
            PluginHookEvent::CommandFinished { server_id, exit_code, duration_ms } => {
                Self::CommandFinished { server_id, exit_code, duration_ms: duration_ms.map(u64::from) }
            }
            PluginHookEvent::TransferFinished { from_server, to_server, directory, ok } => {
                Self::TransferFinished { from_server, to_server, directory, ok }
            }
            PluginHookEvent::ContainerChanged { server_id, target, action, ok } => {
                Self::ContainerChanged(TargetChange { server_id, target, action, ok })
            }
            PluginHookEvent::AppForeground => Self::AppForeground,
            PluginHookEvent::AppBackground => Self::AppBackground,
            PluginHookEvent::PluginEnabled { version } => {
                Self::PluginEnabled(VersionChange { previous: None, version })
            }
            PluginHookEvent::PluginUpdated { previous, version } => {
                Self::PluginUpdated(VersionChange { previous: Some(previous), version })
            }
            PluginHookEvent::PluginDisabling { version } => {
                Self::PluginDisabling(VersionChange { previous: None, version })
            }
            PluginHookEvent::SettingsChanged { keys } => Self::SettingsChanged { keys },
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PluginScheduleCadence {
    Weekly { weekday: u8, hour: u8, minute: u8 },
    Monthly { day: u8, hour: u8, minute: u8 },
}

impl From<TaskCadence> for PluginScheduleCadence {
    fn from(c: TaskCadence) -> Self {
        match c {
            TaskCadence::Weekly { weekday, hour, minute } => Self::Weekly { weekday, hour, minute },
            TaskCadence::Monthly { day, hour, minute } => Self::Monthly { day, hour, minute },
        }
    }
}

/// How a plugin's calls kept ending.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PluginFaultKind {
    /// It crashed, or asked for more memory than it may have.
    Trap,
    /// Its CPU time ran out.
    Cpu,
    /// It did not finish in time.
    Timeout,
}

/// Why a plugin was turned off by the app: until it is turned on again,
/// updated or reloaded.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PluginTripped {
    pub entry: PluginExportKind,
    pub fault: PluginFaultKind,
}

impl From<Tripped> for PluginTripped {
    fn from(t: Tripped) -> Self {
        Self {
            entry: t.entry.into(),
            fault: match t.fault {
                FaultKind::Trap => PluginFaultKind::Trap,
                FaultKind::Cpu => PluginFaultKind::Cpu,
                FaultKind::Timeout => PluginFaultKind::Timeout,
            },
        }
    }
}

/// Pre-action guard metadata declared in `manifest.json`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginGuardInfo {
    /// Guarded action kinds (`container`, `power`, `file-delete`, `stack`).
    pub actions: Vec<String>,
    /// True when `onFailure == "deny"` (fail-closed on timeout/error).
    pub fail_closed: bool,
    /// Per-call guard deadline in milliseconds.
    pub timeout_ms: u32,
}

#[derive(Debug, Clone, PartialEq)]
pub struct PluginInfo {
    pub id: String,
    pub version: String,
    pub title: String,
    pub description: Option<String>,
    pub glyph: String,
    pub tone: String,
    pub icon: Option<String>,
    pub permissions: Vec<String>,
    pub exec_allow: Vec<String>,
    pub http_allow: Vec<String>,
    pub os: Vec<String>,
    pub card_slot: Option<String>,
    pub approved_permissions: Vec<String>,
    pub pending_permissions: Vec<String>,
    pub signer: Option<String>,
    /// Fingerprint of the publisher's own key, when it signed the package.
    pub publisher_key: Option<String>,
    pub wasm_digest: String,
    pub generation: u64,
    pub enabled: bool,
    pub tripped: Option<PluginTripped>,
    /// Why ServerBox withdrew this version, when it did: it cannot be turned on.
    pub revoked: Option<String>,
    /// The version the last update replaced, which [`plugin_rollback`] puts back.
    pub previous_version: Option<String>,
    /// The version it was rolled back from: not installed again unless asked.
    pub rolled_back_from: Option<String>,
    pub is_dev: bool,
    pub has_native_ui: bool,
    pub has_server_card: bool,
    pub has_probes: bool,
    pub has_hooks: bool,
    pub subscribed_hooks: Vec<PluginHookKind>,
    pub has_web_ui: bool,
    /// Whether it has settings to fill in ([`plugin_settings`]).
    pub has_settings: bool,
    /// What it offers to run ([`plugin_run_command`]).
    pub commands: Vec<PluginCommand>,
    /// Pre-action guard metadata when declared in `manifest.json`.
    pub guards: Option<PluginGuardInfo>,
    pub has_dependencies: bool,
    pub methods: Vec<PluginMethodInfo>,
    pub source_path: String,
}

impl From<PluginSnapshot> for PluginInfo {
    fn from(s: PluginSnapshot) -> Self {
        let commands = s
            .commands
            .into_iter()
            .zip(s.raw_commands)
            .map(|(localized, raw)| PluginCommand::of(&s.id, &s.english_title, localized, raw))
            .collect();
        Self {
            id: s.id,
            version: s.version,
            title: s.title,
            description: s.description,
            glyph: s.glyph,
            tone: s.tone,
            icon: s.icon,
            permissions: s.permissions,
            exec_allow: s.exec_allow,
            http_allow: s.http_allow,
            os: s.os,
            card_slot: s.card_slot,
            approved_permissions: s.approved_permissions,
            pending_permissions: s.pending_permissions,
            signer: s.signer,
            publisher_key: s.publisher_key,
            wasm_digest: s.wasm_digest,
            generation: s.generation,
            enabled: s.enabled,
            tripped: s.tripped.map(Into::into),
            revoked: s.revoked,
            previous_version: s.previous_version,
            rolled_back_from: s.rolled_back_from,
            is_dev: s.is_dev,
            has_native_ui: s.has_native_ui,
            has_server_card: s.has_server_card,
            has_probes: s.has_probes,
            has_hooks: s.has_hooks,
            subscribed_hooks: s.subscribed_hooks.into_iter().map(Into::into).collect(),
            has_web_ui: s.has_web_ui,
            has_settings: s.has_settings,
            commands,
            guards: s.guards.map(Into::into),
            has_dependencies: s.has_dependencies,
            methods: s.methods.into_iter().map(Into::into).collect(),
            source_path: s.source_path,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PluginWatchEvent {
    Installed { id: String, generation: u64 },
    Reloaded { id: String, generation: u64 },
    ReloadFailed { id: String, reason: String },
    PermissionsChanged { id: String, pending: Vec<String> },
    Toggled { id: String, enabled: bool },
    Removed { id: String },
}

impl From<PluginEvent> for PluginWatchEvent {
    fn from(e: PluginEvent) -> Self {
        match e {
            PluginEvent::Installed { id, generation } => Self::Installed { id, generation },
            PluginEvent::Reloaded { id, generation } => Self::Reloaded { id, generation },
            PluginEvent::ReloadFailed { id, reason } => Self::ReloadFailed { id, reason },
            PluginEvent::PermissionsChanged { id, pending } => Self::PermissionsChanged { id, pending },
            PluginEvent::Toggled { id, enabled } => Self::Toggled { id, enabled },
            PluginEvent::Removed { id } => Self::Removed { id },
        }
    }
}

/// Lifecycle event cursor held by Dart; call [`close`] before disposing so any
/// in-flight [`next_event`] future wakes immediately without leaking tasks.
#[frb(opaque)]
pub struct PluginEventCursor {
    rx: Mutex<broadcast::Receiver<PluginEvent>>,
    closed: watch::Sender<bool>,
}

impl PluginEventCursor {
    /// Signals any awaiting [`next_event`] call to terminate immediately.
    #[frb(sync)]
    pub fn close(&self) {
        let _ = self.closed.send(true);
    }

    /// Awaits the next plugin lifecycle or hot-reload event; returns `None` when closed.
    pub async fn next_event(&self) -> Option<PluginWatchEvent> {
        let mut closed_rx = self.closed.subscribe();
        if *closed_rx.borrow() {
            return None;
        }
        let mut rx = self.rx.lock().await;
        loop {
            tokio::select! {
                _ = closed_rx.changed() => return None,
                msg = rx.recv() => match msg {
                    Ok(ev) => return Some(ev.into()),
                    Err(broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(broadcast::error::RecvError::Closed) => return None,
                }
            }
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PluginLogLevel {
    Debug,
    Info,
    Warn,
    Error,
}

impl From<wit::sbm::app::host::Level> for PluginLogLevel {
    fn from(l: wit::sbm::app::host::Level) -> Self {
        match l {
            wit::sbm::app::host::Level::Debug => Self::Debug,
            wit::sbm::app::host::Level::Info => Self::Info,
            wit::sbm::app::host::Level::Warn => Self::Warn,
            wit::sbm::app::host::Level::Error => Self::Error,
        }
    }
}

/// Cooperative cancellation handle passed into [`plugin_invoke_cancellable`].
#[frb(opaque)]
pub struct PluginCancelToken {
    tx: watch::Sender<bool>,
}

impl PluginCancelToken {
    /// Signals any in-flight or future invocation bound to this token to cancel
    /// immediately, retaining `true` even before any receiver subscribes.
    #[frb(sync)]
    pub fn cancel(&self) {
        self.tx.send_replace(true);
    }

    #[frb(sync)]
    pub fn is_cancelled(&self) -> bool {
        *self.tx.borrow()
    }
}

/// Allocates a fresh cancellation token for [`plugin_invoke_cancellable`].
#[frb(sync)]
pub fn plugin_cancel_token() -> PluginCancelToken {
    let (tx, _) = watch::channel(false);
    PluginCancelToken { tx }
}

/// Single key-value entry returned by `sbm:app/store.list-entries`.
#[derive(Debug, Clone)]
pub struct PluginStoreEntry {
    pub key: String,
    pub value: Vec<u8>,
    pub updated_at_ms: u64,
    pub expires_at_ms: Option<u64>,
}

/// Host call forwarded from a Wasm plugin to the Flutter host layer.
#[derive(Debug, Clone)]
pub enum PluginHostCall {
    Log { level: PluginLogLevel, message: String },
    Exec { script: String, stdin: Option<Vec<u8>> },
    ExecArgv { argv: Vec<String>, stdin: Option<Vec<u8>> },
    ExecRoot { script: String },
    ExecRootStdin { script: String, stdin: Vec<u8> },
    JobLine { text: String },
    JobRun { script: String },
    JobRunRoot { script: String },
    StoreGet { bucket: String, key: String },
    StoreSet { bucket: String, key: String, value: Vec<u8>, ttl_secs: Option<u32> },
    StoreDelete { bucket: String, key: String },
    StoreClearBucket { bucket: String },
    StoreList { bucket: String, prefix: Option<String>, limit: u32 },
    StoreUsage,
    /// What the user set [key] to, as JSON; a [secret] is not kept with the rest.
    SettingGet { key: String, secret: bool },
    HttpFetch {
        method: String,
        url: String,
        headers: Vec<(String, String)>,
        body: Option<Vec<u8>>,
        timeout_secs: u32,
    },
    CheckServerScope,
    ScheduleList,
    ScheduleSet {
        task_id: String,
        cadence: Option<PluginScheduleCadence>,
    },
    ScheduleRunNow {
        task_id: String,
    },
}

/// Typed reply returned by Dart for a [`PluginHostCall`].
#[derive(Debug, Clone)]
pub enum PluginHostReply {
    Unit,
    Exec { status: i32, stdout: Vec<u8>, stderr: Vec<u8> },
    ExitCode { status: i32 },
    Text { value: String },
    OptionalBytes { value: Option<Vec<u8>> },
    Count { value: u64 },
    StoreEntries { entries: Vec<PluginStoreEntry> },
    StoreUsage { used_bytes: u64, max_bytes: u64 },
    HttpResponse { status: u16, body: Vec<u8> },
    DeadlineExceeded,
    Cancelled,
    PermissionDenied { detail: String },
    FailedPrecondition { detail: String },
    ResourceExhausted { detail: String },
    Unimplemented { detail: String },
    Unavailable { detail: String },
    InvalidArgument { detail: String },
    Internal { detail: String },
}

#[derive(Debug, Clone)]
pub struct PluginInvokeRequest {
    pub plugin_id: String,
    pub kind: PluginExportKind,
    pub method: String,
    pub args_json: String,
    /// Optional isolation scope (e.g. server ID + target fingerprint) enabling
    /// resident Wasmtime instance reuse across calls targeting the same server.
    pub scope: Option<String>,
    /// Optional canonical target server ID used to partition `sbm:app/metrics`.
    pub target_id: Option<String>,
    /// Optional BCP 47 UI locale tag returned by `sbm:app/host.locale`.
    pub locale: Option<String>,
}

type HostCallback = dyn Fn(PluginHostCall) -> DartFnFuture<PluginHostReply> + Send + Sync;

#[frb(ignore)]
struct DartHostBridge {
    callback: Arc<HostCallback>,
    plugin_id: String,
    scope: Option<String>,
    target_id: Option<String>,
    locale: Option<String>,
    exec_allow: Vec<String>,
    http_allow: Vec<String>,
    settings: Vec<SettingDef>,
    cancel: Option<watch::Receiver<bool>>,
    metrics: Arc<MetricStore>,
}

/// DNS resolver enforcing [`sbm_app_runtime::net::HttpPolicy`] at TCP connect
/// time so plugin HTTP calls in the Flutter App cannot be bypassed via DNS
/// rebinding or system proxies.
struct AppPolicyDnsResolver {
    policy: Arc<sbm_app_runtime::net::HttpPolicy>,
    port: u16,
}

impl reqwest::dns::Resolve for AppPolicyDnsResolver {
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

async fn wait_cancel_signal(rx: &mut watch::Receiver<bool>) {
    if *rx.borrow() {
        return;
    }
    if rx.wait_for(|v| *v).await.is_err() {
        // Sender was dropped without signalling cancellation; never trip
        // cancellation spuriously.
        std::future::pending::<()>().await;
    }
}

fn app_http_client(http_allow: &[String], port: u16) -> Result<reqwest::Client, AppError> {
    let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
    if http_allow.is_empty() {
        static PUBLIC_CLIENT: std::sync::OnceLock<reqwest::Client> = std::sync::OnceLock::new();
        if let Some(c) = PUBLIC_CLIENT.get() {
            return Ok(c.clone());
        }
        let policy = Arc::new(sbm_app_runtime::net::HttpPolicy::new(&[], false));
        let client = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(std::time::Duration::from_secs(10))
            .dns_resolver(Arc::new(AppPolicyDnsResolver { policy, port: 0 }))
            .user_agent(concat!("ServerBox/", env!("CARGO_PKG_VERSION")))
            .build()
            .map_err(|e| AppError::Internal(e.to_string()))?;
        return Ok(PUBLIC_CLIENT.get_or_init(|| client).clone());
    }
    type CacheKey = (Vec<String>, u16);
    static CUSTOM_CLIENTS: std::sync::OnceLock<std::sync::Mutex<Vec<(CacheKey, reqwest::Client)>>> =
        std::sync::OnceLock::new();
    let cache = CUSTOM_CLIENTS.get_or_init(|| std::sync::Mutex::new(Vec::new()));
    let key: CacheKey = (http_allow.to_vec(), port);
    {
        let mut entries = cache.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(pos) = entries.iter().position(|(k, _)| *k == key) {
            let entry = entries.remove(pos);
            let client = entry.1.clone();
            entries.push(entry);
            return Ok(client);
        }
    }
    let policy = Arc::new(sbm_app_runtime::net::HttpPolicy::new(http_allow, false));
    let client = reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(std::time::Duration::from_secs(10))
        .dns_resolver(Arc::new(AppPolicyDnsResolver { policy, port }))
        .user_agent(concat!("ServerBox/", env!("CARGO_PKG_VERSION")))
        .build()
        .map_err(|e| AppError::Internal(e.to_string()))?;
    let mut entries = cache.lock().unwrap_or_else(|e| e.into_inner());
    if !entries.iter().any(|(k, _)| *k == key) {
        if entries.len() >= 16 {
            entries.remove(0);
        }
        entries.push((key, client.clone()));
    }
    Ok(client)
}

fn map_reqwest_err(e: reqwest::Error) -> AppError {
    if e.is_timeout() {
        return AppError::DeadlineExceeded;
    }
    let mut source = std::error::Error::source(&e);
    while let Some(err) = source {
        if let Some(io) = err.downcast_ref::<std::io::Error>() {
            if io.kind() == std::io::ErrorKind::PermissionDenied {
                return AppError::PermissionDenied(io.to_string());
            }
        }
        source = err.source();
    }
    AppError::Unavailable(e.without_url().to_string())
}

fn reply_err(r: PluginHostReply) -> AppError {
    match r {
        PluginHostReply::DeadlineExceeded => AppError::DeadlineExceeded,
        PluginHostReply::Cancelled => AppError::Cancelled,
        PluginHostReply::PermissionDenied { detail } => AppError::PermissionDenied(detail),
        PluginHostReply::FailedPrecondition { detail } => AppError::FailedPrecondition(detail),
        PluginHostReply::ResourceExhausted { detail } => AppError::ResourceExhausted(detail),
        PluginHostReply::Unimplemented { detail } => AppError::Unimplemented(detail),
        PluginHostReply::Unavailable { detail } => AppError::Unavailable(detail),
        PluginHostReply::InvalidArgument { detail } => AppError::InvalidArgument(detail),
        PluginHostReply::Internal { detail } => AppError::Internal(detail),
        _ => AppError::Internal("unexpected host reply".into()),
    }
}

async fn host_setting(
    callback: &HostCallback,
    key: &str,
    secret: bool,
) -> Result<Option<serde_json::Value>, AppError> {
    match (callback)(PluginHostCall::SettingGet { key: key.into(), secret }).await {
        PluginHostReply::OptionalBytes { value } => Ok(value.and_then(|json| serde_json::from_slice(&json).ok())),
        other => Err(reply_err(other)),
    }
}

async fn host_store_get(
    callback: &HostCallback,
    bucket: String,
    key: String,
) -> Result<Option<Vec<u8>>, AppError> {
    match (callback)(PluginHostCall::StoreGet { bucket, key }).await {
        PluginHostReply::OptionalBytes { value } => Ok(value),
        other => Err(reply_err(other)),
    }
}

async fn host_store_set(
    callback: &HostCallback,
    bucket: String,
    key: String,
    value: Vec<u8>,
    ttl_secs: Option<u32>,
) -> Result<(), AppError> {
    match (callback)(PluginHostCall::StoreSet { bucket, key, value, ttl_secs }).await {
        PluginHostReply::Unit => Ok(()),
        other => Err(reply_err(other)),
    }
}

async fn host_store_delete(
    callback: &HostCallback,
    bucket: String,
    key: String,
) -> Result<(), AppError> {
    match (callback)(PluginHostCall::StoreDelete { bucket, key }).await {
        PluginHostReply::Unit => Ok(()),
        other => Err(reply_err(other)),
    }
}

async fn host_store_clear_bucket(
    callback: &HostCallback,
    bucket: String,
) -> Result<u64, AppError> {
    match (callback)(PluginHostCall::StoreClearBucket { bucket }).await {
        PluginHostReply::Count { value } => Ok(value),
        other => Err(reply_err(other)),
    }
}

async fn host_store_list(
    callback: &HostCallback,
    bucket: String,
    prefix: Option<String>,
    limit: u32,
) -> Result<Vec<StoreEntry>, AppError> {
    match (callback)(PluginHostCall::StoreList { bucket, prefix, limit }).await {
        PluginHostReply::StoreEntries { entries } => Ok(entries
            .into_iter()
            .map(|e| StoreEntry {
                key: e.key,
                value: e.value,
                updated_at_ms: e.updated_at_ms,
                expires_at_ms: e.expires_at_ms,
            })
            .collect()),
        other => Err(reply_err(other)),
    }
}

async fn host_store_usage(callback: &HostCallback) -> Result<StoreUsage, AppError> {
    match (callback)(PluginHostCall::StoreUsage).await {
        PluginHostReply::StoreUsage { used_bytes, max_bytes } => {
            Ok(StoreUsage { used_bytes, max_bytes })
        }
        other => Err(reply_err(other)),
    }
}

#[async_trait]
impl AppHost for DartHostBridge {
    fn resident_key(&self) -> Option<String> {
        self.scope.clone()
    }

    fn plugin_id(&self) -> Option<&str> {
        Some(self.plugin_id.as_str())
    }

    fn metric_target(&self) -> Option<String> {
        self.target_id.clone()
    }

    fn metric_store(&self) -> Option<Arc<MetricStore>> {
        Some(self.metrics.clone())
    }

    async fn log(&self, level: wit::sbm::app::host::Level, message: String) {
        let _ = (self.callback)(PluginHostCall::Log { level: level.into(), message }).await;
    }

    fn locale(&self) -> String {
        self.locale
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or("en")
            .to_string()
    }

    fn exec_allow(&self) -> &[String] {
        &self.exec_allow
    }

    fn http_allow(&self) -> &[String] {
        &self.http_allow
    }

    fn settings(&self) -> &[SettingDef] {
        &self.settings
    }

    async fn setting(&self, key: &str, secret: bool) -> Result<Option<serde_json::Value>, AppError> {
        host_setting(self.callback.as_ref(), key, secret).await
    }

    async fn exec(&self, script: String, stdin: Option<Vec<u8>>) -> Result<ExecOutput, AppError> {
        if self.target_id.as_deref().is_none_or(str::is_empty) {
            return Err(AppError::Unavailable("serverNotConnected".into()));
        }
        match (self.callback)(PluginHostCall::Exec { script, stdin }).await {
            PluginHostReply::Exec { status, stdout, stderr } => Ok(ExecOutput { status, stdout, stderr }),
            other => Err(reply_err(other)),
        }
    }

    async fn exec_argv(&self, argv: Vec<String>, stdin: Option<Vec<u8>>) -> Result<ExecOutput, AppError> {
        if self.target_id.as_deref().is_none_or(str::is_empty) {
            return Err(AppError::Unavailable("serverNotConnected".into()));
        }
        match (self.callback)(PluginHostCall::ExecArgv { argv, stdin }).await {
            PluginHostReply::Exec { status, stdout, stderr } => Ok(ExecOutput { status, stdout, stderr }),
            other => Err(reply_err(other)),
        }
    }

    async fn exec_root(&self, script: String) -> Result<ExecOutput, AppError> {
        if self.target_id.as_deref().is_none_or(str::is_empty) {
            return Err(AppError::Unavailable("serverNotConnected".into()));
        }
        match (self.callback)(PluginHostCall::ExecRoot { script }).await {
            PluginHostReply::Exec { status, stdout, stderr } => Ok(ExecOutput { status, stdout, stderr }),
            other => Err(reply_err(other)),
        }
    }

    async fn exec_root_stdin(&self, script: String, stdin: Vec<u8>) -> Result<ExecOutput, AppError> {
        if self.target_id.as_deref().is_none_or(str::is_empty) {
            return Err(AppError::Unavailable("serverNotConnected".into()));
        }
        match (self.callback)(PluginHostCall::ExecRootStdin { script, stdin }).await {
            PluginHostReply::Exec { status, stdout, stderr } => Ok(ExecOutput { status, stdout, stderr }),
            other => Err(reply_err(other)),
        }
    }

    async fn store_get(&self, bucket: String, key: String) -> Result<Option<Vec<u8>>, AppError> {
        host_store_get(self.callback.as_ref(), bucket, key).await
    }

    async fn store_set(
        &self,
        bucket: String,
        key: String,
        value: Vec<u8>,
        ttl_secs: Option<u32>,
    ) -> Result<(), AppError> {
        host_store_set(self.callback.as_ref(), bucket, key, value, ttl_secs).await
    }

    async fn store_delete(&self, bucket: String, key: String) -> Result<(), AppError> {
        host_store_delete(self.callback.as_ref(), bucket, key).await
    }

    async fn store_clear_bucket(&self, bucket: String) -> Result<u64, AppError> {
        host_store_clear_bucket(self.callback.as_ref(), bucket).await
    }

    async fn store_list(
        &self,
        bucket: String,
        prefix: Option<String>,
        limit: u32,
    ) -> Result<Vec<StoreEntry>, AppError> {
        host_store_list(self.callback.as_ref(), bucket, prefix, limit).await
    }

    async fn store_usage(&self) -> Result<StoreUsage, AppError> {
        host_store_usage(self.callback.as_ref()).await
    }

    async fn http_fetch(
        &self,
        req: wit::sbm::app::http::Request,
    ) -> Result<wit::sbm::app::http::Response, AppError> {
        const MAX_HTTP_BODY_BYTES: usize = 8 * 1024 * 1024;
        const DEFAULT_TIMEOUT_SECS: u32 = 30;
        const MAX_TIMEOUT_SECS: u32 = 60;

        let mut cancel_rx = self.cancel.clone();
        if cancel_rx.as_ref().is_some_and(|rx| *rx.borrow()) {
            return Err(AppError::Cancelled);
        }

        let policy = sbm_app_runtime::net::HttpPolicy::new(&self.http_allow, false);
        let url = policy
            .check_request(&req.method, &req.url, &req.headers)
            .map_err(AppError::from)?;
        let method = reqwest::Method::from_bytes(req.method.trim().to_ascii_uppercase().as_bytes())
            .map_err(|_| AppError::InvalidArgument("method".into()))?;
        let timeout_secs = if req.timeout_secs == 0 {
            DEFAULT_TIMEOUT_SECS
        } else {
            req.timeout_secs.clamp(1, MAX_TIMEOUT_SECS)
        };
        let timeout = std::time::Duration::from_secs(u64::from(timeout_secs));
        let deadline = tokio::time::Instant::now() + timeout;

        let port = url.port_or_known_default().unwrap_or(0);
        let client = app_http_client(&self.http_allow, port)?;
        let mut builder = client.request(method, url);
        for (k, v) in &req.headers {
            let name = reqwest::header::HeaderName::from_bytes(k.as_bytes())
                .map_err(|_| AppError::InvalidArgument("header".into()))?;
            let value = reqwest::header::HeaderValue::from_str(v)
                .map_err(|_| AppError::InvalidArgument("header".into()))?;
            builder = builder.header(name, value);
        }
        if let Some(body) = req.body {
            builder = builder.body(body);
        }

        // Enforce live server-scope revocation before sending the native HTTP
        // request so removing a server from `pluginAllowedServers` takes effect
        // immediately for running invocations, bounded by the request deadline.
        if self.target_id.as_deref().is_some_and(|s| !s.is_empty()) {
            let Some(scope_remaining) = deadline.checked_duration_since(tokio::time::Instant::now())
            else {
                return Err(AppError::DeadlineExceeded);
            };
            let scope_fut = tokio::time::timeout(
                scope_remaining,
                (self.callback)(PluginHostCall::CheckServerScope),
            );
            let scope_reply = if let Some(rx) = cancel_rx.as_mut() {
                tokio::select! {
                    _ = wait_cancel_signal(rx) => return Err(AppError::Cancelled),
                    reply = scope_fut => reply.map_err(|_| AppError::DeadlineExceeded)?,
                }
            } else {
                scope_fut.await.map_err(|_| AppError::DeadlineExceeded)?
            };
            match scope_reply {
                PluginHostReply::Unit => {}
                other => return Err(reply_err(other)),
            }
        }

        let Some(send_remaining) = deadline.checked_duration_since(tokio::time::Instant::now())
        else {
            return Err(AppError::DeadlineExceeded);
        };
        let send_fut = builder.timeout(send_remaining).send();
        let mut response = if let Some(rx) = cancel_rx.as_mut() {
            tokio::select! {
                _ = wait_cancel_signal(rx) => return Err(AppError::Cancelled),
                res = send_fut => res.map_err(map_reqwest_err)?,
            }
        } else {
            send_fut.await.map_err(map_reqwest_err)?
        };

        let status = response.status().as_u16();
        let bodyless = req.method.trim().eq_ignore_ascii_case("HEAD")
            || (100..200).contains(&status)
            || status == 204
            || status == 304;
        if !bodyless && response.content_length().is_some_and(|n| n > MAX_HTTP_BODY_BYTES as u64) {
            return Err(AppError::Unavailable("tooLarge".into()));
        }

        let mut out = Vec::new();
        loop {
            let Some(remaining) = deadline.checked_duration_since(tokio::time::Instant::now()) else {
                return Err(AppError::DeadlineExceeded);
            };
            let next_chunk = if let Some(rx) = cancel_rx.as_mut() {
                tokio::select! {
                    _ = wait_cancel_signal(rx) => return Err(AppError::Cancelled),
                    res = tokio::time::timeout(remaining, response.chunk()) => {
                        res.map_err(|_| AppError::DeadlineExceeded)?.map_err(map_reqwest_err)?
                    }
                }
            } else {
                tokio::time::timeout(remaining, response.chunk())
                    .await
                    .map_err(|_| AppError::DeadlineExceeded)?
                    .map_err(map_reqwest_err)?
            };
            let Some(chunk) = next_chunk else { break };
            if out.len().saturating_add(chunk.len()) > MAX_HTTP_BODY_BYTES {
                return Err(AppError::Unavailable("tooLarge".into()));
            }
            out.extend_from_slice(&chunk);
        }
        Ok(wit::sbm::app::http::Response { status, body: out })
    }

    async fn job_line(&self, text: String) {
        let _ = (self.callback)(PluginHostCall::JobLine { text }).await;
    }

    async fn job_run(&self, script: String) -> Result<i32, AppError> {
        if self.target_id.as_deref().is_none_or(str::is_empty) {
            return Err(AppError::InvalidArgument("target_id is required".into()));
        }
        match (self.callback)(PluginHostCall::JobRun { script }).await {
            PluginHostReply::ExitCode { status } => Ok(status),
            other => Err(reply_err(other)),
        }
    }

    async fn job_run_root(&self, script: String) -> Result<i32, AppError> {
        if self.target_id.as_deref().is_none_or(str::is_empty) {
            return Err(AppError::InvalidArgument("target_id is required".into()));
        }
        match (self.callback)(PluginHostCall::JobRunRoot { script }).await {
            PluginHostReply::ExitCode { status } => Ok(status),
            other => Err(reply_err(other)),
        }
    }

    async fn schedule_list(&self) -> Result<Vec<TaskSchedule>, AppError> {
        match (self.callback)(PluginHostCall::ScheduleList).await {
            PluginHostReply::Text { value } => serde_json::from_str(&value)
                .map_err(|e| AppError::Internal(format!("invalid schedule payload: {e}"))),
            other => Err(reply_err(other)),
        }
    }

    async fn schedule_set(
        &self,
        task_id: String,
        cadence: Option<TaskCadence>,
    ) -> Result<Vec<TaskSchedule>, AppError> {
        match (self.callback)(PluginHostCall::ScheduleSet {
            task_id,
            cadence: cadence.map(Into::into),
        })
        .await
        {
            PluginHostReply::Text { value } => serde_json::from_str(&value)
                .map_err(|e| AppError::Internal(format!("invalid schedule payload: {e}"))),
            other => Err(reply_err(other)),
        }
    }

    async fn schedule_run_now(&self, task_id: String) -> Result<(), AppError> {
        match (self.callback)(PluginHostCall::ScheduleRunNow { task_id }).await {
            PluginHostReply::Unit => Ok(()),
            other => Err(reply_err(other)),
        }
    }
}

/// Initializes the global plugin manager rooted at [root_dir] and starts the
/// local dev-directory hot-reload watcher. Safe to call repeatedly.
///
/// [host_version] is this app's own (`1.0.<build>`), for packages that name the
/// versions they run on.
pub async fn plugin_init(root_dir: String, host_version: String) -> Result<(), PluginBridgeError> {
    let mut guard = slot_lock().lock().await;
    if guard.is_some() {
        return Ok(());
    }
    let version = HostVersion::of_host(&host_version).ok_or_else(|| PluginBridgeError::InvalidArguments {
        detail: format!("host version `{host_version}`"),
    })?;
    let host = *HOST.get_or_init(|| Host { name: "app", version });
    let root = PathBuf::from(root_dir);
    let metrics = shared_metrics();
    let mgr = tokio::task::spawn_blocking(move || {
        PluginManager::with_engine_and_metrics(root, shared_engine().clone(), metrics)
            .map(|mgr| mgr.with_host(host))
    })
        .await
        .map_err(|e| PluginBridgeError::Io { detail: e.to_string() })??;
    let mgr = Arc::new(mgr);
    let watcher_stop = mgr.spawn_dev_watcher(DEV_WATCH_INTERVAL);
    *guard = Some(RuntimeSlot { manager: mgr, _watcher_stop: watcher_stop });
    Ok(())
}

/// Subscribes to plugin installation, hot-reload, permission, toggle, and removal events.
pub async fn plugin_subscribe_events() -> Result<PluginEventCursor, PluginBridgeError> {
    let mgr = get_manager().await?;
    let (closed, _) = watch::channel(false);
    Ok(PluginEventCursor { rx: Mutex::new(mgr.subscribe()), closed })
}

/// Inspects a `.fsba` package without installing or compiling it.
pub async fn plugin_inspect_fsba(bytes: Vec<u8>, locale: String) -> Result<PluginPreview, PluginBridgeError> {
    let preview = tokio::task::spawn_blocking(move || PluginManager::inspect_fsba(&bytes, &locale, HOST.get().copied()))
        .await
        .map_err(|e| PluginBridgeError::Io { detail: e.to_string() })??;
    Ok(preview.into())
}

/// Inspects a local dev directory without mounting or compiling it.
pub async fn plugin_inspect_dev_dir(dir: String, locale: String) -> Result<PluginPreview, PluginBridgeError> {
    let preview = tokio::task::spawn_blocking(move || PluginManager::inspect_dev_dir(&PathBuf::from(dir), &locale, HOST.get().copied()))
        .await
        .map_err(|e| PluginBridgeError::Io { detail: e.to_string() })??;
    Ok(preview.into())
}

/// Expected live plugin state enforced atomically at commit time so
/// automatic updates cannot downgrade or reinstall a changed/removed plugin.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginExpectedInstall {
    pub generation: u64,
    pub version: String,
    pub wasm_digest: String,
}

impl From<PluginExpectedInstall> for ExpectedInstallState {
    fn from(v: PluginExpectedInstall) -> Self {
        Self {
            reg_id: None,
            generation: v.generation,
            version: v.version,
            wasm_digest: v.wasm_digest,
        }
    }
}

/// Installs or atomically upgrades a `.fsba` plugin package.
#[allow(clippy::too_many_arguments)]
pub async fn plugin_install_fsba(
    bytes: Vec<u8>,
    locale: String,
    approve_permissions: bool,
    reviewed_permissions: Option<Vec<String>>,
    reviewed_exec_allow: Option<Vec<String>>,
    reviewed_http_allow: Option<Vec<String>>,
    reviewed_guards: Option<PluginGuardInfo>,
    pre_approved_permissions: Option<Vec<String>>,
    initial_enabled: Option<bool>,
    expected_state: Option<PluginExpectedInstall>,
) -> Result<PluginInfo, PluginBridgeError> {
    let parsed_guards = parse_guard_info(reviewed_guards)?;
    let check_guards = reviewed_permissions.is_some() || parsed_guards.is_some();
    let mgr = get_manager().await?;
    let mgr_install = mgr.clone();
    let loc = locale.clone();
    let expected: Option<ExpectedInstallState> = expected_state.map(Into::into);
    let snap = tokio::task::spawn_blocking(move || {
        let reviewed = ExpectedApproval {
            permissions: reviewed_permissions.as_deref(),
            exec_allow: reviewed_exec_allow.as_deref(),
            http_allow: reviewed_http_allow.as_deref(),
            guards: check_guards.then_some(parsed_guards.as_ref()),
            ..Default::default()
        };
        mgr_install.install_fsba_with_grants(
            &bytes,
            &loc,
            approve_permissions,
            &reviewed,
            pre_approved_permissions.as_deref(),
            initial_enabled,
            expected.as_ref(),
        )
    })
    .await
    .map_err(|e| PluginBridgeError::Io { detail: e.to_string() })??;
    if snap.has_hooks {
        mgr.hydrate_hooks().await;
        if let Some(updated) = mgr.get(&snap.id, &locale) {
            return Ok(updated.into());
        }
    }
    Ok(snap.into())
}

fn parse_guard_info(info: Option<PluginGuardInfo>) -> Result<Option<GuardDef>, PluginBridgeError> {
    match info {
        Some(g) => {
            let actions = g
                .actions
                .iter()
                .map(|a| GuardKind::from_name(a))
                .collect::<Option<Vec<_>>>()
                .ok_or(PluginBridgeError::PermissionsChanged)?;
            Ok(Some(GuardDef {
                actions,
                timeout_ms: g.timeout_ms,
                on_failure: if g.fail_closed { OnFailure::Deny } else { OnFailure::Allow },
            }))
        }
        None => Ok(None),
    }
}

/// Mounts a local development directory (`manifest.json` + `backend.wasm`)
/// with automatic hot reload on file changes.
#[allow(clippy::too_many_arguments)]
pub async fn plugin_mount_dev_dir(
    dir: String,
    locale: String,
    approve_permissions: bool,
    reviewed_permissions: Option<Vec<String>>,
    reviewed_exec_allow: Option<Vec<String>>,
    reviewed_http_allow: Option<Vec<String>>,
    reviewed_guards: Option<PluginGuardInfo>,
) -> Result<PluginInfo, PluginBridgeError> {
    let parsed_guards = parse_guard_info(reviewed_guards)?;
    let check_guards = reviewed_permissions.is_some() || parsed_guards.is_some();
    let mgr = get_manager().await?;
    let mgr_mount = mgr.clone();
    let loc = locale.clone();
    let snap = tokio::task::spawn_blocking(move || {
        let reviewed = ExpectedApproval {
            permissions: reviewed_permissions.as_deref(),
            exec_allow: reviewed_exec_allow.as_deref(),
            http_allow: reviewed_http_allow.as_deref(),
            guards: check_guards.then_some(parsed_guards.as_ref()),
            ..Default::default()
        };
        mgr_mount.mount_dev_dir_checked(
            PathBuf::from(dir),
            &loc,
            approve_permissions,
            &reviewed,
        )
    })
    .await
    .map_err(|e| PluginBridgeError::Io { detail: e.to_string() })??;
    if snap.has_hooks {
        mgr.hydrate_hooks().await;
        if let Some(updated) = mgr.get(&snap.id, &locale) {
            return Ok(updated.into());
        }
    }
    Ok(snap.into())
}

/// Atomically reloads [id] from disk; keeps the previous generation active if
/// compilation or validation fails and never silently grants new permissions.
pub async fn plugin_reload(id: String, locale: String) -> Result<PluginInfo, PluginBridgeError> {
    replace_with(locale, move |mgr, locale| mgr.reload(&id, locale)).await
}

/// Takes in the official catalog's `revocations` ([raw], its JSON): turns off
/// what it withdraws, whose ids are answered. One that is not signed by
/// ServerBox, or no newer than the one in force, changes nothing.
pub async fn plugin_set_revocations(raw: String) -> Result<Vec<String>, PluginBridgeError> {
    let mgr = get_manager().await?;
    tokio::task::spawn_blocking(move || {
        let list = Revocations::read(&raw).map_err(|e| match e {
            "tooLarge" => PluginBridgeError::PackageTooLarge,
            "malformed" => PluginBridgeError::InvalidArguments {
                detail: "malformed revocations".to_string(),
            },
            _ => PluginBridgeError::BadSignature,
        })?;
        Ok(mgr.set_revocations(list)?)
    })
    .await
    .map_err(|e| PluginBridgeError::Io { detail: e.to_string() })?
}

/// Puts back the version the last update replaced, with what was approved for it.
/// When [expected_version] is given, refuses with `Superseded` if the retained
/// version changed in the meantime.
pub async fn plugin_rollback(
    id: String,
    locale: String,
    expected_version: Option<String>,
) -> Result<PluginInfo, PluginBridgeError> {
    replace_with(locale, move |mgr, locale| {
        mgr.rollback_version(&id, expected_version.as_deref(), locale)
    })
    .await
}

/// Runs [replace] off the executor and answers the plugin, its hooks known.
async fn replace_with(
    locale: String,
    replace: impl FnOnce(&PluginManager, &str) -> Result<PluginSnapshot, ManagerError> + Send + 'static,
) -> Result<PluginInfo, PluginBridgeError> {
    let mgr = get_manager().await?;
    let mgr_replace = mgr.clone();
    let loc = locale.clone();
    let snap = tokio::task::spawn_blocking(move || replace(&mgr_replace, &loc))
        .await
        .map_err(|e| PluginBridgeError::Io { detail: e.to_string() })??;
    if snap.has_hooks {
        mgr.hydrate_hooks().await;
        if let Some(updated) = mgr.get(&snap.id, &locale) {
            return Ok(updated.into());
        }
    }
    Ok(snap.into())
}

/// Explicitly approves permissions for [id], rejecting if the manifest or
/// installed instance changed since the user reviewed it.
#[allow(clippy::too_many_arguments)]
pub async fn plugin_approve_permissions(
    id: String,
    locale: String,
    expected_permissions: Option<Vec<String>>,
    expected_exec_allow: Option<Vec<String>>,
    expected_http_allow: Option<Vec<String>>,
    expected_generation: Option<u64>,
    expected_wasm_digest: Option<String>,
    expected_guards: Option<PluginGuardInfo>,
) -> Result<PluginInfo, PluginBridgeError> {
    let parsed_guards = parse_guard_info(expected_guards)?;
    let check_guards = expected_permissions.is_some() || parsed_guards.is_some();
    let mgr = get_manager().await?;
    let snap = tokio::task::spawn_blocking(move || {
        let expected = ExpectedApproval {
            permissions: expected_permissions.as_deref(),
            exec_allow: expected_exec_allow.as_deref(),
            http_allow: expected_http_allow.as_deref(),
            generation: expected_generation,
            wasm_digest: expected_wasm_digest.as_deref(),
            guards: check_guards.then_some(parsed_guards.as_ref()),
        };
        mgr.approve_permissions_checked(&id, &expected, &locale)
    })
    .await
    .map_err(|e| PluginBridgeError::Io { detail: e.to_string() })??;
    Ok(snap.into())
}

pub async fn plugin_set_enabled(id: String, enabled: bool, locale: String) -> Result<(), PluginBridgeError> {
    let mgr = get_manager().await?;
    tokio::task::spawn_blocking(move || mgr.set_enabled(&id, enabled, &locale))
        .await
        .map_err(|e| PluginBridgeError::Io { detail: e.to_string() })??;
    Ok(())
}

pub async fn plugin_remove(id: String) -> Result<(), PluginBridgeError> {
    let mgr = get_manager().await?;
    tokio::task::spawn_blocking(move || mgr.remove(&id))
        .await
        .map_err(|e| PluginBridgeError::Io { detail: e.to_string() })??;
    Ok(())
}

pub async fn plugin_list(locale: String) -> Result<Vec<PluginInfo>, PluginBridgeError> {
    let mgr = get_manager().await?;
    mgr.hydrate_hooks().await;
    Ok(mgr.list(&locale).into_iter().map(Into::into).collect())
}

/// Returns true if [id] is loaded OR tracked as any unresolved registry record.
///
/// Used by bundled seeders to distinguish genuinely fresh installations from
/// recoveries of existing pre-ledger records so prior permission revocations
/// are never overwritten with silent auto-approval.
pub async fn plugin_has_known_id(id: String) -> Result<bool, PluginBridgeError> {
    let mgr = get_manager().await?;
    Ok(mgr.has_known_id(&id))
}

/// An unresolved (failed-to-restore) fail-closed guard whose actions still
/// require calling [`plugin_guard`] instead of short-circuiting.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginUnresolvedGuard {
    pub id: String,
    pub title: String,
    pub actions: Vec<String>,
}

/// Returns true if [id] is loaded OR tracked as an unresolved local dev mount
/// (e.g. a temporarily unmounted dev directory), preventing bundled seeders
/// from clobbering user dev mounts while still allowing recovery of broken or
/// WIT-incompatible installed `.fsba` archives.
pub async fn plugin_has_live_or_unresolved_dev(id: String) -> Result<bool, PluginBridgeError> {
    let mgr = get_manager().await?;
    Ok(mgr.has_live_or_unresolved_dev(&id))
}

/// Returns unresolved fail-closed guards so the Flutter host never
/// short-circuits past them when no live guards match an action.
pub async fn plugin_unresolved_fail_closed_guards(
    locale: Option<String>,
) -> Result<Vec<PluginUnresolvedGuard>, PluginBridgeError> {
    let mgr = get_manager().await?;
    let loc = locale.as_deref().unwrap_or("en");
    Ok(mgr
        .unresolved_fail_closed_guards(loc)
        .into_iter()
        .map(|(id, title, def)| PluginUnresolvedGuard {
            id,
            title,
            actions: def.actions.iter().map(|k| k.as_str().to_string()).collect(),
        })
        .collect())
}

async fn invoke_inner(
    req: PluginInvokeRequest,
    cancel: Option<watch::Receiver<bool>>,
    host_call: impl Fn(PluginHostCall) -> DartFnFuture<PluginHostReply> + Send + Sync + 'static,
) -> Result<String, PluginBridgeError> {
    let mgr = get_manager().await?;
    let args: serde_json::Value = if req.args_json.trim().is_empty() {
        serde_json::json!({})
    } else {
        serde_json::from_str(&req.args_json)
            .map_err(|e| PluginBridgeError::InvalidArguments { detail: e.to_string() })?
    };
    let plugin_id = req.plugin_id.clone();
    let scope = req.scope.clone().filter(|s| !s.is_empty());
    let target_id = req.target_id.clone().filter(|s| !s.is_empty());
    let locale = req.locale.clone();
    let metrics = mgr.metrics();
    let (val, policy) = mgr
        .invoke_cancellable_with_host(
            &req.plugin_id,
            req.kind.into(),
            &req.method,
            &args,
            move |policy, effective_cancel| {
                Arc::new(DartHostBridge {
                    callback: Arc::new(host_call),
                    plugin_id,
                    scope,
                    target_id,
                    locale,
                    exec_allow: policy.exec_allow.clone(),
                    http_allow: policy.http_allow.clone(),
                    settings: policy.settings.clone(),
                    cancel: Some(effective_cancel),
                    metrics,
                })
            },
            cancel,
        )
        .await
        .map_err(|err| match err {
            InvokeFailure::Invoke(InvokeError::UnknownMethod) => {
                PluginBridgeError::UnknownMethod { method: req.method.clone() }
            }
            other => other.into(),
        })?;
    if req.kind == PluginExportKind::Ui {
        let has_status = policy.has_permission("status");
        let has_network = policy.has_permission("network");
        let canonical = match req.method.as_str() {
            "spec" => {
                let spec = match &val {
                    serde_json::Value::String(s) => parse_ui_spec_str(s),
                    other => parse_ui_spec(other),
                }
                .map_err(|detail| PluginBridgeError::InvalidUiTree { detail })?;
                validate_spec_metric_permissions(&spec, &req.plugin_id, has_status)
                    .map_err(|_| PluginBridgeError::PermissionDenied { permission: "status".into() })?;
                validate_spec_image_permissions(&spec, has_network)
                    .map_err(|_| PluginBridgeError::PermissionDenied { permission: "network".into() })?;
                serde_json::to_string(&spec)
                    .map_err(|e| PluginBridgeError::InvalidUiTree { detail: e.to_string() })?
            }
            "action" => {
                let res = match &val {
                    serde_json::Value::String(s) => parse_ui_action_result_str(s),
                    other => parse_ui_action_result(other),
                }
                .map_err(|detail| PluginBridgeError::InvalidUiTree { detail })?;
                serde_json::to_string(&res)
                    .map_err(|e| PluginBridgeError::InvalidUiTree { detail: e.to_string() })?
            }
            "card" => {
                let tree = match &val {
                    serde_json::Value::String(s) => parse_ui_tree_str(s),
                    other => parse_ui_tree(other),
                }
                .map_err(|detail| PluginBridgeError::InvalidUiTree { detail })?;
                validate_card_tree(&tree)
                    .map_err(|detail| PluginBridgeError::InvalidUiTree { detail })?;
                validate_tree_metric_permissions(&tree, &req.plugin_id, has_status)
                    .map_err(|_| PluginBridgeError::PermissionDenied { permission: "status".into() })?;
                validate_tree_image_permissions(&tree, has_network)
                    .map_err(|_| PluginBridgeError::PermissionDenied { permission: "network".into() })?;
                serde_json::to_string(&tree)
                    .map_err(|e| PluginBridgeError::InvalidUiTree { detail: e.to_string() })?
            }
            _ => {
                return Err(PluginBridgeError::UnknownMethod {
                    method: req.method,
                });
            }
        };
        return Ok(canonical);
    }
    Ok(val.to_string())
}

/// Invokes a plugin's exported `api`, `jobs`, or `ui` method and returns the
/// JSON-encoded answer.
pub async fn plugin_invoke(
    req: PluginInvokeRequest,
    host_call: impl Fn(PluginHostCall) -> DartFnFuture<PluginHostReply> + Send + Sync + 'static,
) -> Result<String, PluginBridgeError> {
    invoke_inner(req, None, host_call).await
}

/// Invokes a plugin's exported method with cooperative cancellation via [cancel].
pub async fn plugin_invoke_cancellable(
    req: PluginInvokeRequest,
    cancel: &PluginCancelToken,
    host_call: impl Fn(PluginHostCall) -> DartFnFuture<PluginHostReply> + Send + Sync + 'static,
) -> Result<String, PluginBridgeError> {
    invoke_inner(req, Some(cancel.tx.subscribe()), host_call).await
}

/// Where a command is offered.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PluginCommandContext {
    Global,
    Server,
    File,
    Container,
    Process,
}

impl From<CommandContext> for PluginCommandContext {
    fn from(c: CommandContext) -> Self {
        match c {
            CommandContext::Global => Self::Global,
            CommandContext::Server => Self::Server,
            CommandContext::File => Self::File,
            CommandContext::Container => Self::Container,
            CommandContext::Process => Self::Process,
        }
    }
}

/// A command a plugin offers.
#[derive(Debug, Clone, PartialEq)]
pub struct PluginCommand {
    pub id: String,
    pub title: String,
    pub description: Option<String>,
    pub icon: Option<String>,
    pub contexts: Vec<PluginCommandContext>,
    /// Asked about before it runs.
    pub destructive: bool,
    /// Asked for before it runs, each at its default.
    pub args: Vec<PluginSetting>,
    /// `Mod+Shift+K`: `Mod` is Command on Apple's keyboards, else Control.
    pub shortcut: Option<String>,
    /// How an agent has it, when it is fit for one.
    pub tool: Option<PluginCommandTool>,
}

/// A command as an agent's tool, in the language of its plugin's title.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginCommandTool {
    pub name: String,
    pub description: String,
    /// A JSON schema: what [`plugin_tool_call`] reads.
    pub schema: String,
}

impl PluginCommand {
    /// [def] is localized for UI display while [raw] retains English texts so
    /// Agent/MCP tool descriptions and JSON schemas remain stable across UI locales.
    fn of(plugin_id: &str, english_plugin_title: &str, def: CommandDef, raw: CommandDef) -> Self {
        Self {
            tool: raw.agent.then(|| PluginCommandTool {
                name: tool_name(plugin_id, &raw.id),
                description: raw.tool_description(english_plugin_title),
                schema: raw.tool_schema().to_string(),
            }),
            title: def.title_for(""),
            description: def.description_for(""),
            id: def.id,
            icon: def.icon,
            contexts: def.contexts.into_iter().map(Into::into).collect(),
            destructive: def.destructive,
            args: def.args.into_iter().map(|arg| field_of(arg, &serde_json::Map::new(), "")).collect(),
            shortcut: def.shortcut,
        }
    }
}

/// What a command is run on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PluginCommandTarget {
    Global,
    Server,
    File { path: String, directory: bool },
    Container { id: String, name: String },
    Process { pid: u32, name: String },
}

impl From<CommandTarget> for PluginCommandTarget {
    fn from(t: CommandTarget) -> Self {
        match t {
            CommandTarget::Global => Self::Global,
            CommandTarget::Server => Self::Server,
            CommandTarget::File { path, directory } => Self::File { path, directory },
            CommandTarget::Container { id, name } => Self::Container { id, name },
            CommandTarget::Process { pid, name } => Self::Process { pid, name },
        }
    }
}

impl From<PluginCommandTarget> for CommandTarget {
    fn from(t: PluginCommandTarget) -> Self {
        match t {
            PluginCommandTarget::Global => Self::Global,
            PluginCommandTarget::Server => Self::Server,
            PluginCommandTarget::File { path, directory } => Self::File { path, directory },
            PluginCommandTarget::Container { id, name } => Self::Container { id, name },
            PluginCommandTarget::Process { pid, name } => Self::Process { pid, name },
        }
    }
}

/// How a command ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PluginCommandAnswer {
    /// What it has to say, when it has something.
    Done { text: Option<String> },
    /// Not run: what is wrong with its arguments; [detail] is for an agent.
    Refused { problems: Vec<PluginSettingProblem>, detail: String },
}

/// What a tool call asks a command to run on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginToolCall {
    pub target: PluginCommandTarget,
    /// A JSON object.
    pub args: String,
}

/// What an agent's [arguments] ask [command] of plugin [id] for, as
/// [`plugin_run_command`] takes it.
pub async fn plugin_tool_call(
    id: String,
    command: String,
    server_id: Option<String>,
    arguments: String,
) -> Result<PluginToolCall, PluginBridgeError> {
    let invalid = |detail: String| PluginBridgeError::InvalidArguments { detail };
    let arguments = serde_json::from_str(&arguments).map_err(|e| invalid(e.to_string()))?;
    let call = get_manager()
        .await?
        .agent_tool_call(&id, &command, server_id, &arguments)
        .map_err(|err| match err {
            sbm_app_runtime::manager::AgentToolCallError::Manager(e) => e.into(),
            sbm_app_runtime::manager::AgentToolCallError::NotForAgent => {
                PluginBridgeError::PermissionDenied { permission: "agent".into() }
            }
            sbm_app_runtime::manager::AgentToolCallError::UnknownCommand(method) => {
                PluginBridgeError::UnknownMethod { method }
            }
            sbm_app_runtime::manager::AgentToolCallError::InvalidArguments(detail) => invalid(detail),
        })?;
    Ok(PluginToolCall { target: call.target.into(), args: serde_json::Value::Object(call.args).to_string() })
}

/// Atomically authorizes, parses, validates, and runs [command] of plugin [id]
/// for an agent under a single registration snapshot.
#[allow(clippy::too_many_arguments)]
pub async fn plugin_run_agent_command(
    id: String,
    command: String,
    arguments: String,
    scope: Option<String>,
    server_id: Option<String>,
    locale: Option<String>,
    expected_generation: Option<u64>,
    expected_wasm_digest: Option<String>,
    cancel: &PluginCancelToken,
    host_call: impl Fn(PluginHostCall) -> DartFnFuture<PluginHostReply> + Send + Sync + 'static,
) -> Result<PluginCommandAnswer, PluginBridgeError> {
    let invalid = |detail: String| PluginBridgeError::InvalidArguments { detail };
    let arguments: serde_json::Value =
        serde_json::from_str(&arguments).map_err(|e| invalid(e.to_string()))?;
    let mgr = get_manager().await?;
    let metrics = mgr.metrics();
    let plugin_id = id.clone();
    let normalized_server_id = server_id.filter(|s| !s.is_empty());
    let host_server_id = normalized_server_id.clone();
    let host_scope = scope.filter(|s| !s.is_empty());
    let ran = mgr
        .run_agent_command(
            &id,
            &command,
            normalized_server_id,
            &arguments,
            expected_generation,
            expected_wasm_digest.as_deref(),
            move |policy, effective_cancel, target| {
                // Global commands must never inherit a server scope or target, and
                // server-targeted agent commands stay isolated in an `agent:` pool
                // keyed by the caller's target-topology fingerprint.
                let (effective_scope, effective_target) = match target {
                    CommandTarget::Global => (None, None),
                    _ => {
                        let resident = host_scope
                            .as_deref()
                            .or(host_server_id.as_deref())
                            .map(|s| format!("agent:{s}"));
                        (resident, host_server_id)
                    }
                };
                Arc::new(DartHostBridge {
                    callback: Arc::new(host_call),
                    plugin_id,
                    scope: effective_scope,
                    target_id: effective_target,
                    locale,
                    exec_allow: policy.exec_allow.clone(),
                    http_allow: policy.http_allow.clone(),
                    settings: policy.settings.clone(),
                    cancel: Some(effective_cancel),
                    metrics,
                })
            },
            Some(cancel.tx.subscribe()),
        )
        .await;
    match ran {
        Ok(text) => Ok(PluginCommandAnswer::Done { text }),
        Err(sbm_app_runtime::manager::AgentCommandFailure::Call(err)) => Err(match err {
            sbm_app_runtime::manager::AgentToolCallError::Manager(e) => e.into(),
            sbm_app_runtime::manager::AgentToolCallError::NotForAgent => {
                PluginBridgeError::PermissionDenied { permission: "agent".into() }
            }
            sbm_app_runtime::manager::AgentToolCallError::UnknownCommand(method) => {
                PluginBridgeError::UnknownMethod { method }
            }
            sbm_app_runtime::manager::AgentToolCallError::InvalidArguments(detail) => invalid(detail),
        }),
        Err(sbm_app_runtime::manager::AgentCommandFailure::Command(
            CommandFailure::Refused(e @ CommandError::Arguments(_)),
        )) => Ok(PluginCommandAnswer::Refused {
            detail: e.explain(),
            problems: match e {
                CommandError::Arguments(refused) => refused,
                CommandError::Unknown | CommandError::WrongContext | CommandError::InvalidTarget(_) => {
                    Default::default()
                }
            }
            .into_iter()
            .map(|(key, e)| PluginSettingProblem {
                key,
                error: e.map_or(PluginSettingError::Unknown, Into::into),
            })
            .collect(),
        }),
        Err(sbm_app_runtime::manager::AgentCommandFailure::Command(
            CommandFailure::Refused(CommandError::InvalidTarget(detail)),
        )) => Err(invalid(detail)),
        Err(sbm_app_runtime::manager::AgentCommandFailure::Command(
            CommandFailure::Refused(CommandError::Unknown | CommandError::WrongContext),
        )) => Err(PluginBridgeError::UnknownMethod { method: command }),
        Err(sbm_app_runtime::manager::AgentCommandFailure::Command(CommandFailure::Invoke(e))) => {
            Err(e.into())
        }
    }
}

/// Runs [command] of plugin [id] on [target], of server [target_id] when it has
/// one, with [args], a JSON object. The rest is as for
/// [`plugin_invoke_cancellable`].
#[allow(clippy::too_many_arguments)]
pub async fn plugin_run_command(
    id: String,
    command: String,
    target: PluginCommandTarget,
    args: String,
    scope: Option<String>,
    target_id: Option<String>,
    locale: Option<String>,
    cancel: &PluginCancelToken,
    host_call: impl Fn(PluginHostCall) -> DartFnFuture<PluginHostReply> + Send + Sync + 'static,
) -> Result<PluginCommandAnswer, PluginBridgeError> {
    let mgr = get_manager().await?;
    let metrics = mgr.metrics();
    let cmd_target: CommandTarget = target.into();
    let (effective_scope, effective_target) = match &cmd_target {
        CommandTarget::Global => (None, None),
        _ => (
            scope.filter(|s| !s.is_empty()),
            target_id.filter(|s| !s.is_empty()),
        ),
    };
    let call = CommandCall {
        command,
        server_id: effective_target.clone(),
        target: cmd_target,
        args: setting_values(&args)?,
    };
    let plugin_id = id.clone();
    let ran = mgr
        .run_command(
            &id,
            &call,
            move |policy, effective_cancel| {
                Arc::new(DartHostBridge {
                    callback: Arc::new(host_call),
                    plugin_id,
                    scope: effective_scope,
                    target_id: effective_target,
                    locale,
                    exec_allow: policy.exec_allow.clone(),
                    http_allow: policy.http_allow.clone(),
                    settings: policy.settings.clone(),
                    cancel: Some(effective_cancel),
                    metrics,
                })
            },
            Some(cancel.tx.subscribe()),
        )
        .await;
    match ran {
        Ok(text) => Ok(PluginCommandAnswer::Done { text }),
        Err(CommandFailure::Refused(e)) => {
            Ok(PluginCommandAnswer::Refused { detail: e.explain(), problems: argument_problems(e, call.command)? })
        }
        Err(CommandFailure::Invoke(e)) => Err(e.into()),
    }
}

/// What is wrong with each argument.
fn argument_problems(e: CommandError, command: String) -> Result<Vec<PluginSettingProblem>, PluginBridgeError> {
    match e {
        CommandError::Arguments(refused) => Ok(refused
            .into_iter()
            .map(|(key, e)| PluginSettingProblem { key, error: e.map_or(PluginSettingError::Unknown, Into::into) })
            .collect()),
        CommandError::InvalidTarget(detail) => Err(PluginBridgeError::InvalidArguments { detail }),
        // Neither is offered: an update since it was.
        CommandError::Unknown | CommandError::WrongContext => Err(PluginBridgeError::UnknownMethod { method: command }),
    }
}

/// What is wrong with [args], a JSON object, for [command] of plugin [id] on a
/// server; nothing is run.
pub async fn plugin_check_command(
    id: String,
    command: String,
    args: String,
) -> Result<Vec<PluginSettingProblem>, PluginBridgeError> {
    let call = CommandCall { command, server_id: None, target: CommandTarget::Server, args: setting_values(&args)? };
    match get_manager().await?.check_command(&id, &call) {
        Ok(()) => Ok(Vec::new()),
        Err(CommandFailure::Refused(e)) => argument_problems(e, call.command),
        Err(CommandFailure::Invoke(e)) => Err(e.into()),
    }
}

/// What a plugin's setting is set to.
#[derive(Debug, Clone, PartialEq)]
pub enum PluginSettingValue {
    Text { value: String },
    Number { value: f64 },
    Flag { value: bool },
}

impl From<SettingValue> for PluginSettingValue {
    fn from(v: SettingValue) -> Self {
        match v {
            SettingValue::Text(value) => Self::Text { value },
            SettingValue::Number(value) => Self::Number { value },
            SettingValue::Flag(value) => Self::Flag { value },
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginSettingOption {
    pub value: String,
    pub title: String,
}

#[derive(Debug, Clone, PartialEq)]
pub enum PluginSettingKind {
    Text { max_length: u32 },
    Number { min: Option<f64>, max: Option<f64>, integer: bool },
    Flag,
    Select { options: Vec<PluginSettingOption> },
    Secret { max_length: u32 },
}

/// One field of a plugin's settings form.
#[derive(Debug, Clone, PartialEq)]
pub struct PluginSetting {
    pub key: String,
    pub title: String,
    pub description: Option<String>,
    pub required: bool,
    pub kind: PluginSettingKind,
    /// What it is set to, else its default; never a secret's.
    pub value: Option<PluginSettingValue>,
}

/// Why a value was refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PluginSettingError {
    Required,
    WrongType,
    TooLong,
    OutOfRange,
    NotWhole,
    NotAnOption,
    /// This version of the plugin has no such setting.
    Unknown,
}

impl From<SettingError> for PluginSettingError {
    fn from(e: SettingError) -> Self {
        match e {
            SettingError::Required => Self::Required,
            SettingError::WrongType => Self::WrongType,
            SettingError::TooLong => Self::TooLong,
            SettingError::OutOfRange => Self::OutOfRange,
            SettingError::NotWhole => Self::NotWhole,
            SettingError::NotAnOption => Self::NotAnOption,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginSettingProblem {
    pub key: String,
    pub error: PluginSettingError,
}

fn setting_values(json: &str) -> Result<serde_json::Map<String, serde_json::Value>, PluginBridgeError> {
    serde_json::from_str(json).map_err(|e| PluginBridgeError::InvalidArguments { detail: e.to_string() })
}

/// [def] as a form's field, filled in from [stored].
fn field_of(def: SettingDef, stored: &serde_json::Map<String, serde_json::Value>, locale: &str) -> PluginSetting {
    let max = |n: Option<u32>| n.unwrap_or(MAX_TEXT_CHARS);
    PluginSetting {
        title: def.title_for(locale),
        description: def.description_for(locale),
        required: def.required,
        value: if def.is_secret() { None } else { def.effective(stored.get(&def.key)).map(Into::into) },
        key: def.key,
        kind: match def.kind {
            SettingKind::String { max_length, .. } => PluginSettingKind::Text { max_length: max(max_length) },
            SettingKind::Secret { max_length } => PluginSettingKind::Secret { max_length: max(max_length) },
            SettingKind::Number { min, max, integer, .. } => PluginSettingKind::Number { min, max, integer },
            SettingKind::Bool { .. } => PluginSettingKind::Flag,
            SettingKind::Select { options, .. } => PluginSettingKind::Select {
                options: options
                    .into_iter()
                    .map(|o| PluginSettingOption {
                        title: localized_text(&o.title, locale).unwrap_or_else(|| o.value.clone()),
                        value: o.value,
                    })
                    .collect(),
            },
        },
    }
}

/// [id]'s settings form, filled in from [stored]: the JSON object of what the
/// user set, a secret left out.
pub async fn plugin_settings(
    id: String,
    stored: String,
    locale: String,
) -> Result<Vec<PluginSetting>, PluginBridgeError> {
    let stored = setting_values(&stored)?;
    let defs = get_manager().await?.settings(&id)?;
    Ok(defs.into_iter().map(|def| field_of(def, &stored, &locale)).collect())
}

/// Result of [`plugin_check_settings`], bundling validation problems with the
/// live `secret_keys` and `generation` observed under the same manifest lock.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginSettingsCheck {
    pub problems: Vec<PluginSettingProblem>,
    pub secret_keys: Vec<String>,
    pub generation: u64,
}

/// Checks [values], a JSON object, against [id]'s settings under a single lock,
/// rejecting if [expected_generation] changed or any key in
/// [expected_secret_keys] being saved is no longer declared `secret`.
pub async fn plugin_check_settings(
    id: String,
    values: String,
    expected_generation: Option<u64>,
    expected_secret_keys: Option<Vec<String>>,
) -> Result<PluginSettingsCheck, PluginBridgeError> {
    let values = setting_values(&values)?;
    let checked = get_manager().await?.check_settings_checked(
        &id,
        &values,
        expected_generation,
        expected_secret_keys.as_deref(),
    )?;
    Ok(PluginSettingsCheck {
        problems: checked
            .problems
            .into_iter()
            .map(|(key, e)| PluginSettingProblem {
                key,
                error: e.map_or(PluginSettingError::Unknown, Into::into),
            })
            .collect(),
        secret_keys: checked.secret_keys,
        generation: checked.generation,
    })
}

/// What a hook or a guard asks of Dart: which plugin, and the call.
type HookHostCall = dyn Fn(String, PluginHostCall) -> DartFnFuture<PluginHostReply> + Send + Sync;

/// The host of a call to [plugin_id] nobody opened a page for, its instances kept
/// by [what] and the server topology fingerprint ([scope]) it is about.
#[allow(clippy::too_many_arguments)]
fn unattended_bridge(
    host_call: &Arc<HookHostCall>,
    what: &str,
    plugin_id: &str,
    policy: &InvocationPolicy,
    scope: Option<&str>,
    target_id: Option<&str>,
    locale: Option<&str>,
    cancel: watch::Receiver<bool>,
    metrics: &Arc<MetricStore>,
) -> Arc<dyn AppHost> {
    let (host_call, id) = (host_call.clone(), plugin_id.to_string());
    let normalized_target = target_id.filter(|t| !t.is_empty());
    let resident_scope = scope
        .filter(|s| !s.is_empty())
        .or(normalized_target)
        .map(|s| format!("{what}:{s}"));
    Arc::new(DartHostBridge {
        callback: Arc::new(move |call| host_call(id.clone(), call)),
        plugin_id: plugin_id.to_string(),
        scope: resident_scope,
        target_id: normalized_target.map(str::to_string),
        locale: locale.map(str::to_string),
        exec_allow: policy.exec_allow.clone(),
        http_allow: policy.http_allow.clone(),
        settings: policy.settings.clone(),
        cancel: Some(cancel),
        metrics: metrics.clone(),
    })
}

/// Dispatches a typed lifecycle hook event to every enabled plugin subscribed
/// to `event`'s kind, or to [only] when it is that plugin's own affair. Returns
/// the list of plugin IDs that succeeded.
#[allow(clippy::too_many_arguments)]
pub async fn plugin_dispatch_hook(
    event: PluginHookEvent,
    only: Option<String>,
    scope: Option<String>,
    target_id: Option<String>,
    excluded_plugins: Option<Vec<String>>,
    locale: Option<String>,
    host_call: impl Fn(String, PluginHostCall) -> DartFnFuture<PluginHostReply> + Send + Sync + 'static,
) -> Result<Vec<String>, PluginBridgeError> {
    let mgr = get_manager().await?;
    let hook_event: HookEvent = event.into();
    let kind = hook_event.kind();
    let shared_cb: Arc<HookHostCall> = Arc::new(host_call);
    let metrics = mgr.metrics();
    let excluded_set = excluded_plugins.map(|v| v.into_iter().collect::<std::collections::BTreeSet<_>>());
    let results = mgr
        .dispatch_hook_filtered_with_policy(
            &hook_event,
            only.as_deref(),
            excluded_set.as_ref(),
            |plugin_id, policy, cancel| {
                unattended_bridge(
                    &shared_cb,
                    "hook",
                    plugin_id,
                    policy,
                    scope.as_deref(),
                    target_id.as_deref(),
                    locale.as_deref(),
                    cancel,
                    &metrics,
                )
            },
        )
        .await;
    Ok(heard(kind, results))
}

/// The plugins that took a hook of [kind], the others logged.
fn heard(kind: HookKind, results: Vec<(String, Result<(), InvokeFailure>)>) -> Vec<String> {
    results
        .into_iter()
        .filter_map(|(id, res)| match res {
            Ok(()) => Some(id),
            Err(err) => {
                log::warn!("plugin hook {kind:?} failed for {id}: {err:?}");
                None
            }
        })
        .collect()
}

/// Tells the plugins that watch metrics of those that changed on server
/// [target_id]; the plugins that were. The rest is as for
/// [`plugin_dispatch_hook`].
pub async fn plugin_tell_metric_changes(
    target_id: String,
    scope: Option<String>,
    excluded_plugins: Option<Vec<String>>,
    locale: Option<String>,
    host_call: impl Fn(String, PluginHostCall) -> DartFnFuture<PluginHostReply> + Send + Sync + 'static,
) -> Result<Vec<String>, PluginBridgeError> {
    let mgr = get_manager().await?;
    let metrics = mgr.metrics();
    let excluded = excluded_plugins.map(|v| v.into_iter().collect::<std::collections::BTreeSet<_>>());
    let host_call: Arc<HookHostCall> = Arc::new(host_call);
    let results = mgr
        .dispatch_metric_changes(&target_id, excluded.as_ref(), |plugin_id, policy, cancel| {
            unattended_bridge(
                &host_call,
                "hook",
                plugin_id,
                policy,
                scope.as_deref(),
                Some(&target_id),
                locale.as_deref(),
                cancel,
                &metrics,
            )
        })
        .await;
    Ok(heard(HookKind::MetricsChanged, results))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PluginPowerAction {
    Shutdown,
    Reboot,
    Suspend,
}

/// What is about to be done to a server.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PluginGuardedAction {
    /// [action] as `sbm_parser::container::ContainerAction` names it, on the
    /// container or image [target]; empty for one about all of them.
    Container { target: String, action: String },
    Power { action: PluginPowerAction },
    /// The paths deleted, a folder with what is in it.
    FileDelete { paths: Vec<String> },
}

impl From<PluginGuardedAction> for GuardedAction {
    fn from(action: PluginGuardedAction) -> Self {
        match action {
            PluginGuardedAction::Container { target, action } => Self::Container(TargetAction { target, action }),
            PluginGuardedAction::Power { action } => Self::Power(match action {
                PluginPowerAction::Shutdown => PowerAction::Shutdown,
                PluginPowerAction::Reboot => PowerAction::Reboot,
                PluginPowerAction::Suspend => PowerAction::Suspend,
            }),
            PluginGuardedAction::FileDelete { paths } => Self::FileDelete(paths),
        }
    }
}

/// A plugin that does not let an action be done.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginObjection {
    pub id: String,
    pub title: String,
    /// In the plugin's words, empty when it gave none; none when it did not
    /// answer and is set to refuse then.
    pub reason: Option<String>,
}

impl From<Objection> for PluginObjection {
    fn from(Objection { id, title, reason }: Objection) -> Self {
        Self { id, title, reason }
    }
}

/// Asks the plugins that guard [action] whether it may be done to server
/// [target_id]; those that object. The rest is as for [`plugin_dispatch_hook`].
pub async fn plugin_guard(
    action: PluginGuardedAction,
    target_id: String,
    scope: Option<String>,
    excluded_plugins: Option<Vec<String>>,
    locale: String,
    host_call: impl Fn(String, PluginHostCall) -> DartFnFuture<PluginHostReply> + Send + Sync + 'static,
) -> Result<Vec<PluginObjection>, PluginBridgeError> {
    let mgr = get_manager().await?;
    let metrics = mgr.metrics();
    let excluded = excluded_plugins.map(|v| v.into_iter().collect::<std::collections::BTreeSet<_>>());
    let host_call: Arc<HookHostCall> = Arc::new(host_call);
    let objections = mgr
        .guard(&target_id, &action.into(), excluded.as_ref(), &locale, |plugin_id, policy, cancel| {
            unattended_bridge(
                &host_call,
                "guard",
                plugin_id,
                policy,
                scope.as_deref(),
                Some(&target_id),
                Some(&locale),
                cancel,
                &metrics,
            )
        })
        .await;
    Ok(objections.into_iter().map(Into::into).collect())
}

/// What one kind of a plugin's entry points used, in microseconds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginEntryUsage {
    pub kind: PluginExportKind,
    pub calls: i64,
    /// Those that ended without an answer: a crash, no time left, cancelled.
    pub unanswered: i64,
    /// Time the plugin itself ran.
    pub cpu_us: i64,
    pub max_cpu_us: i64,
    /// Time its calls took, what they waited for included.
    pub wall_us: i64,
    pub max_wall_us: i64,
}

/// A probe the app runs for a plugin on its own.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginProbeCadence {
    pub id: String,
    /// While the server's page is open, and otherwise.
    pub focused_secs: u32,
    pub background_secs: u32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginUsage {
    pub loaded_secs: i64,
    /// The most memory one instance held, in bytes.
    pub peak_memory: i64,
    pub entries: Vec<PluginEntryUsage>,
    pub probes: Vec<PluginProbeCadence>,
}

/// What plugin [id]'s calls used since it was loaded; none before its first.
pub async fn plugin_usage(id: String) -> Result<Option<PluginUsage>, PluginBridgeError> {
    let (usage, probes) = get_manager().await?.usage(&id)?;
    let Some(usage) = usage else { return Ok(None) };
    let secs = |ms: u64| (ms / 1000) as u32;
    let count = |n: u64| i64::try_from(n).unwrap_or(i64::MAX);
    Ok(Some(PluginUsage {
        loaded_secs: count(usage.loaded_secs),
        peak_memory: count(usage.peak_memory),
        entries: usage
            .entries
            .into_iter()
            .map(|(kind, e)| PluginEntryUsage {
                kind: kind.into(),
                calls: count(e.calls),
                unanswered: count(e.unanswered),
                cpu_us: count(e.cpu_us),
                max_cpu_us: count(e.max_cpu_us),
                wall_us: count(e.wall_us),
                max_wall_us: count(e.max_wall_us),
            })
            .collect(),
        probes: probes
            .into_iter()
            .filter_map(|p| {
                let (focused, background) = (p.tier.interval_ms(true)?, p.tier.interval_ms(false)?);
                Some(PluginProbeCadence { id: p.id, focused_secs: secs(focused), background_secs: secs(background) })
            })
            .collect(),
    }))
}

/// Evicts idle resident Wasmtime Stores older than [max_age_secs] (or all idle
/// Stores when `0`), returning the number of Stores released.
pub async fn plugin_trim_idle_instances(max_age_secs: u64) -> Result<u64, PluginBridgeError> {
    let mgr = get_manager().await?;
    Ok(mgr.trim_idle_instances(std::time::Duration::from_secs(max_age_secs)) as u64)
}

/// Typed metric value mirrored from `sbm:app/metrics`.
#[derive(Debug, Clone, PartialEq)]
pub enum PluginMetricValue {
    Gauge { value: f64 },
    Counter { value: u64 },
    Ratio { value: f64 },
    Text { value: String },
    State { value: String },
}

impl From<PluginMetricValue> for MetricValue {
    fn from(v: PluginMetricValue) -> Self {
        match v {
            PluginMetricValue::Gauge { value } => Self::Gauge(value),
            PluginMetricValue::Counter { value } => Self::Counter(value),
            PluginMetricValue::Ratio { value } => Self::Ratio(value),
            PluginMetricValue::Text { value } => Self::Text(value),
            PluginMetricValue::State { value } => Self::State(value),
        }
    }
}

impl From<MetricValue> for PluginMetricValue {
    fn from(v: MetricValue) -> Self {
        match v {
            MetricValue::Gauge(value) => Self::Gauge { value },
            MetricValue::Counter(value) => Self::Counter { value },
            MetricValue::Ratio(value) => Self::Ratio { value },
            MetricValue::Text(value) => Self::Text { value },
            MetricValue::State(value) => Self::State { value },
        }
    }
}

/// Single metric sample mirrored from `sbm:app/metrics`.
#[derive(Debug, Clone, PartialEq)]
pub struct PluginMetricSample {
    pub key: String,
    pub labels: Vec<(String, String)>,
    pub value: PluginMetricValue,
    pub ts_ms: u64,
    pub unit: Option<String>,
}

impl From<PluginMetricSample> for MetricSample {
    fn from(s: PluginMetricSample) -> Self {
        Self {
            key: s.key,
            labels: s.labels,
            value: s.value.into(),
            ts_ms: s.ts_ms,
            unit: s.unit,
        }
    }
}

impl From<MetricSample> for PluginMetricSample {
    fn from(s: MetricSample) -> Self {
        Self {
            key: s.key,
            labels: s.labels,
            value: s.value.into(),
            ts_ms: s.ts_ms,
            unit: s.unit,
        }
    }
}

/// Single point in a numeric metric's time-series ring buffer.
#[derive(Debug, Clone, PartialEq)]
pub struct PluginSeriesPoint {
    pub ts_ms: u64,
    pub value: f64,
}

impl From<SeriesPoint> for PluginSeriesPoint {
    fn from(p: SeriesPoint) -> Self {
        Self { ts_ms: p.ts_ms, value: p.value }
    }
}

/// Publishes host-owned `core.*` metric samples for [target_id] and returns the
/// target's updated monotonic revision.
#[frb(sync)]
pub fn plugin_metrics_publish_core(
    target_id: String,
    samples: Vec<PluginMetricSample>,
) -> Result<u64, PluginBridgeError> {
    let store = shared_metrics();
    let converted: Vec<MetricSample> = samples.into_iter().map(Into::into).collect();
    store
        .publish_core(&target_id, converted)
        .map_err(|err| match err {
            AppError::PermissionDenied(permission) => PluginBridgeError::PermissionDenied { permission },
            other => {
                let (code, message) = InvokeError::app_error_code(&other);
                PluginBridgeError::AppError { code: code.to_string(), message }
            }
        })
}

/// Synchronously reads latest metric samples matching [prefix] for [target_id].
#[frb(sync)]
pub fn plugin_metrics_query_latest(
    target_id: String,
    prefix: String,
) -> Vec<PluginMetricSample> {
    shared_metrics()
        .host_query_latest(&target_id, &prefix)
        .into_iter()
        .map(Into::into)
        .collect()
}

/// Synchronously reads ring-buffer points for exact `(key, labels)` within
/// [window_secs] (`0` returns all buffered points).
#[frb(sync)]
pub fn plugin_metrics_query_series(
    target_id: String,
    key: String,
    labels: Vec<(String, String)>,
    window_secs: u32,
) -> Vec<PluginSeriesPoint> {
    shared_metrics()
        .host_query_series(&target_id, &key, labels, window_secs)
        .into_iter()
        .map(Into::into)
        .collect()
}

/// Authoritative monotonic metric revisions for one target server, split by
/// plugin owner so hosts never have to guess which plugin published a delta.
pub struct PluginTargetRevisions {
    pub revision: u64,
    pub by_plugin: Vec<(String, u64)>,
}

/// Returns the monotonic metric revision counter for [target_id].
#[frb(sync)]
pub fn plugin_metrics_revision(target_id: String) -> u64 {
    shared_metrics().revision(&target_id)
}

/// Returns authoritative target and per-plugin metric revisions for [target_id].
#[frb(sync)]
pub fn plugin_metrics_revisions(target_id: String) -> PluginTargetRevisions {
    let (revision, by_plugin) = shared_metrics().plugin_revisions(&target_id);
    PluginTargetRevisions {
        revision,
        by_plugin,
    }
}

/// Releases all metric state buffered for [target_id].
#[frb(sync)]
pub fn plugin_metrics_remove_target(target_id: String) {
    shared_metrics().remove_target(&target_id);
}

/// Opaque compiled SSH probe batch holding framing metadata and subscribers
/// until the single-RTT SSH stdout returns to [`plugin_complete_ssh_probes`].
#[frb(opaque)]
pub struct PluginProbeBatch {
    plan: ProbePlan,
    compiled: CompiledSshBatch,
}

impl PluginProbeBatch {
    #[frb(sync)]
    pub fn script(&self) -> String {
        self.compiled.script.clone()
    }

    #[frb(sync)]
    pub fn probe_count(&self) -> u32 {
        self.plan.items.len() as u32
    }

    #[frb(sync)]
    pub fn plugin_ids(&self) -> Vec<String> {
        self.plan.plugin_ids()
    }
}

/// Per-plugin timing and outcome captured during `probes.parse()`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginProbeTiming {
    pub plugin_id: String,
    pub duration_ms: u64,
    pub ok: bool,
}

/// Summary returned after delivering probe payloads to subscribing plugins.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginProbeRunSummary {
    pub parsed_plugins: Vec<String>,
    pub failed_plugins: Vec<String>,
    pub timings: Vec<PluginProbeTiming>,
    pub metrics_revision: u64,
}

#[frb(ignore)]
struct ProbeParseHost {
    callback: Arc<HostCallback>,
    plugin_id: String,
    target_id: String,
    settings: Vec<SettingDef>,
    metrics: Arc<MetricStore>,
}

#[async_trait]
impl AppHost for ProbeParseHost {
    fn resident_key(&self) -> Option<String> {
        Some(format!("probe:{}", self.target_id))
    }

    fn plugin_id(&self) -> Option<&str> {
        Some(self.plugin_id.as_str())
    }

    fn metric_target(&self) -> Option<String> {
        Some(self.target_id.clone())
    }

    fn metric_store(&self) -> Option<Arc<MetricStore>> {
        Some(self.metrics.clone())
    }

    async fn log(&self, level: wit::sbm::app::host::Level, message: String) {
        let _ = (self.callback)(PluginHostCall::Log { level: level.into(), message }).await;
    }

    fn settings(&self) -> &[SettingDef] {
        &self.settings
    }

    async fn setting(&self, key: &str, secret: bool) -> Result<Option<serde_json::Value>, AppError> {
        host_setting(self.callback.as_ref(), key, secret).await
    }

    async fn exec(&self, _script: String, _stdin: Option<Vec<u8>>) -> Result<ExecOutput, AppError> {
        Err(AppError::PermissionDenied("probeParseNoExec".into()))
    }

    async fn exec_root(&self, _script: String) -> Result<ExecOutput, AppError> {
        Err(AppError::PermissionDenied("probeParseNoExec".into()))
    }

    async fn store_get(&self, bucket: String, key: String) -> Result<Option<Vec<u8>>, AppError> {
        host_store_get(self.callback.as_ref(), bucket, key).await
    }

    async fn store_set(
        &self,
        bucket: String,
        key: String,
        value: Vec<u8>,
        ttl_secs: Option<u32>,
    ) -> Result<(), AppError> {
        host_store_set(self.callback.as_ref(), bucket, key, value, ttl_secs).await
    }

    async fn store_delete(&self, bucket: String, key: String) -> Result<(), AppError> {
        host_store_delete(self.callback.as_ref(), bucket, key).await
    }

    async fn store_clear_bucket(&self, bucket: String) -> Result<u64, AppError> {
        host_store_clear_bucket(self.callback.as_ref(), bucket).await
    }

    async fn store_list(
        &self,
        bucket: String,
        prefix: Option<String>,
        limit: u32,
    ) -> Result<Vec<StoreEntry>, AppError> {
        host_store_list(self.callback.as_ref(), bucket, prefix, limit).await
    }

    async fn store_usage(&self) -> Result<StoreUsage, AppError> {
        host_store_usage(self.callback.as_ref()).await
    }

    async fn http_fetch(
        &self,
        _req: wit::sbm::app::http::Request,
    ) -> Result<wit::sbm::app::http::Response, AppError> {
        Err(AppError::PermissionDenied("probeParseNoNetwork".into()))
    }
}

async fn run_local_probe_cmd(cmd: &str, timeout: Duration) -> ProbePayload {
    #[cfg(not(unix))]
    {
        let _ = (cmd, timeout);
        return ProbePayload::Failed(AppError::Unimplemented("unsupportedOs".into()));
    }
    #[cfg(unix)]
    {
        use std::process::Stdio;
        use tokio::io::AsyncReadExt;

        let mut command = tokio::process::Command::new("sh");
        command.env_clear();
        for key in [
            "PATH",
            "HOME",
            "USER",
            "LANG",
            "TMPDIR",
            "TZ",
            "WSL_INTEROP",
            "WSL_DISTRO_NAME",
        ] {
            if let Some(val) = std::env::var_os(key) {
                command.env(key, val);
            }
        }
        command.env("LC_ALL", "C");
        let mut child = match command
            .arg("-c")
            .arg(cmd)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .process_group(0)
            .kill_on_drop(true)
            .spawn()
        {
            Ok(c) => c,
            Err(e) => return ProbePayload::Failed(AppError::Unavailable(e.to_string())),
        };
        let pgid = child.id().map(|p| p as libc::pid_t);

        let mut out_pipe = child.stdout.take();
        let mut err_pipe = child.stderr.take();
        let read_bounded = |pipe: Option<tokio::process::ChildStdout>| async move {
            let mut buf = Vec::new();
            if let Some(p) = pipe {
                let _ = p.take(MAX_CMD_OUTPUT_BYTES as u64).read_to_end(&mut buf).await;
            }
            buf
        };
        let read_err = |pipe: Option<tokio::process::ChildStderr>| async move {
            let mut buf = Vec::new();
            if let Some(p) = pipe {
                let _ = p.take(MAX_CMD_OUTPUT_BYTES as u64).read_to_end(&mut buf).await;
            }
            buf
        };

        struct KillPgidOnDrop(Option<libc::pid_t>);
        impl Drop for KillPgidOnDrop {
            fn drop(&mut self) {
                if let Some(pgid) = self.0.take().filter(|&p| p > 0) {
                    unsafe {
                        libc::killpg(pgid, libc::SIGKILL);
                    }
                }
            }
        }
        let mut pgid_guard = KillPgidOnDrop(pgid);

        // Drain pipes before waiting so the leader stays unreaped (holding its
        // PGID) if a grandchild keeps pipes open until timeout or cancellation.
        match tokio::time::timeout(timeout, async {
            let (stdout, stderr) = tokio::join!(
                read_bounded(out_pipe.take()),
                read_err(err_pipe.take()),
            );
            let waited = child.wait().await;
            pgid_guard.0 = None;
            match waited {
                Ok(st) => ProbePayload::CmdOutput(ProbeCmdOutput {
                    status: st.code().unwrap_or(-1),
                    stdout,
                    stderr,
                }),
                Err(e) => ProbePayload::Failed(AppError::Unavailable(e.to_string())),
            }
        })
        .await
        {
            Ok(payload) => payload,
            Err(_) => {
                // Leader is unreaped, so `pgid` still uniquely names this group.
                drop(pgid_guard);
                let _ = child.start_kill();
                // Do not await reaping here: a child stuck in uninterruptible
                // I/O would stall the batch and hold a probe permit past its
                // deadline. Dropping `child` delegates reaping to Tokio's
                // orphan queue (with `kill_on_drop(true)` already enabled).
                ProbePayload::Failed(AppError::DeadlineExceeded)
            }
        }
    }
}

async fn fan_out_and_parse(
    mgr: Arc<PluginManager>,
    plan: &ProbePlan,
    slot_payloads: &std::collections::HashMap<String, ProbePayload>,
    target_id: &str,
    excluded_plugins: Option<&std::collections::BTreeSet<String>>,
    host_call: Arc<dyn Fn(String, PluginHostCall) -> DartFnFuture<PluginHostReply> + Send + Sync>,
) -> PluginProbeRunSummary {
    let grouped = plan.fan_out(slot_payloads);
    let metrics = shared_metrics();
    let mut join_set = tokio::task::JoinSet::new();
    let mut task_plugins = std::collections::HashMap::with_capacity(grouped.len());

    for ((plugin_id, reg_id, generation), results) in grouped {
        if excluded_plugins.is_some_and(|ex| ex.contains(&plugin_id)) {
            continue;
        }
        let mgr_c = mgr.clone();
        let cb = host_call.clone();
        let pid_cb = plugin_id.clone();
        let pid_key = plugin_id.clone();
        let host: Arc<dyn AppHost> = Arc::new(ProbeParseHost {
            callback: Arc::new(move |call| (cb)(pid_cb.clone(), call)),
            plugin_id: plugin_id.clone(),
            target_id: target_id.to_string(),
            settings: mgr.settings(&plugin_id).unwrap_or_default(),
            metrics: metrics.clone(),
        });
        let task_id = join_set
            .spawn(async move {
                let started = std::time::Instant::now();
                let res = mgr_c
                    .invoke_probe_parse(&plugin_id, Some((reg_id, generation)), &results, host, None)
                    .await;
                let duration_ms = started.elapsed().as_millis().min(u64::MAX as u128) as u64;
                (plugin_id, duration_ms, res)
            })
            .id();
        task_plugins.insert(task_id, pid_key);
    }

    let mut parsed_plugins = Vec::new();
    let mut failed_plugins = Vec::new();
    let mut timings = Vec::new();
    while let Some(joined) = join_set.join_next().await {
        match joined {
            Ok((plugin_id, duration_ms, res)) => {
                let ok = res.is_ok();
                match res {
                    Ok(()) => parsed_plugins.push(plugin_id.clone()),
                    Err(err) => {
                        log::warn!("probe parse failed for {plugin_id}: {err:?}");
                        failed_plugins.push(plugin_id.clone());
                    }
                }
                timings.push(PluginProbeTiming {
                    plugin_id,
                    duration_ms,
                    ok,
                });
            }
            Err(join_err) => {
                if let Some(plugin_id) = task_plugins.remove(&join_err.id()) {
                    log::warn!("probe parse task aborted for {plugin_id}: {join_err}");
                    failed_plugins.push(plugin_id.clone());
                    timings.push(PluginProbeTiming {
                        plugin_id,
                        duration_ms: 0,
                        ok: false,
                    });
                } else {
                    log::warn!("probe parse task aborted: {join_err}");
                }
            }
        }
    }
    parsed_plugins.sort();
    failed_plugins.sort();
    timings.sort_by(|a, b| a.plugin_id.cmp(&b.plugin_id));

    PluginProbeRunSummary {
        parsed_plugins,
        failed_plugins,
        timings,
        metrics_revision: metrics.revision(target_id),
    }
}

/// Fast check returning whether at least one enabled plugin declares probes.
pub async fn plugin_has_probe_plugins() -> bool {
    match get_manager().await {
        Ok(mgr) => mgr.has_any_probe_plugins(),
        Err(_) => false,
    }
}

/// Plans due probes for an SSH server and compiles them into one single-RTT
/// POSIX shell script. Returns `None` when no probes are due.
pub async fn plugin_plan_ssh_probes(
    target_id: String,
    target_os: String,
    focused: bool,
    excluded_plugins: Option<Vec<String>>,
) -> Result<Option<PluginProbeBatch>, PluginBridgeError> {
    let mgr = get_manager().await?;
    if !mgr.has_any_probe_plugins() {
        return Ok(None);
    }
    let excluded_set = excluded_plugins.map(|v| v.into_iter().collect::<std::collections::BTreeSet<_>>());
    let plan = mgr
        .plan_probes_filtered(&target_id, &target_os, focused, monotonic_ms(), excluded_set.as_ref())
        .await;
    if plan.is_empty() {
        return Ok(None);
    }
    let compiled = compile_ssh_batch(&plan).map_err(|detail| PluginBridgeError::Io { detail })?;
    Ok(Some(PluginProbeBatch { plan, compiled }))
}

/// Parses raw stdout from a [`PluginProbeBatch`] SSH execution and dispatches
/// each plugin's `probes.parse()` concurrently via the resident instance pool.
pub async fn plugin_complete_ssh_probes(
    batch: &PluginProbeBatch,
    stdout: Vec<u8>,
    target_id: String,
    excluded_plugins: Option<Vec<String>>,
    host_call: impl Fn(String, PluginHostCall) -> DartFnFuture<PluginHostReply> + Send + Sync + 'static,
) -> Result<PluginProbeRunSummary, PluginBridgeError> {
    if target_id != batch.plan.target_id {
        return Err(PluginBridgeError::InvalidArguments {
            detail: format!(
                "probe target mismatch: expected '{}', got '{target_id}'",
                batch.plan.target_id
            ),
        });
    }
    let mgr = get_manager().await?;
    let slot_payloads = parse_ssh_batch_output(&batch.compiled, &stdout);
    let excluded_set = excluded_plugins.map(|v| v.into_iter().collect::<std::collections::BTreeSet<_>>());
    Ok(fan_out_and_parse(
        mgr,
        &batch.plan,
        &slot_payloads,
        &target_id,
        excluded_set.as_ref(),
        Arc::new(host_call),
    )
    .await)
}

/// Local probes (child processes and blocking reads) running at once.
const MAX_LOCAL_PROBE_CONCURRENCY: usize = 4;

/// Plans and runs due probes for the local host (`ServerTransport.local`):
/// `read-files` executes via 0-fork `std::fs::read` while `exec-cmd` runs
/// directly via local `sh -c` in an isolated process group.
pub async fn plugin_run_local_probes(
    target_id: String,
    target_os: String,
    focused: bool,
    excluded_plugins: Option<Vec<String>>,
    host_call: impl Fn(String, PluginHostCall) -> DartFnFuture<PluginHostReply> + Send + Sync + 'static,
) -> Result<PluginProbeRunSummary, PluginBridgeError> {
    let mgr = get_manager().await?;
    let metrics = shared_metrics();
    if !mgr.has_any_probe_plugins() {
        return Ok(PluginProbeRunSummary {
            parsed_plugins: Vec::new(),
            failed_plugins: Vec::new(),
            timings: Vec::new(),
            metrics_revision: metrics.revision(&target_id),
        });
    }
    let excluded_set = excluded_plugins.map(|v| v.into_iter().collect::<std::collections::BTreeSet<_>>());
    let plan = mgr
        .plan_probes_filtered(&target_id, &target_os, focused, monotonic_ms(), excluded_set.as_ref())
        .await;
    if plan.is_empty() {
        return Ok(PluginProbeRunSummary {
            parsed_plugins: Vec::new(),
            failed_plugins: Vec::new(),
            timings: Vec::new(),
            metrics_revision: metrics.revision(&target_id),
        });
    }

    let host_cb = Arc::new(host_call);
    static LOCAL_PROBE_PERMITS: std::sync::LazyLock<Arc<tokio::sync::Semaphore>> =
        std::sync::LazyLock::new(|| Arc::new(tokio::sync::Semaphore::new(MAX_LOCAL_PROBE_CONCURRENCY)));
    let permits = LOCAL_PROBE_PERMITS.clone();
    let mut join_set = tokio::task::JoinSet::new();
    let mut task_slots = std::collections::HashMap::with_capacity(plan.items.len());
    for item in &plan.items {
        let slot_id = item.slot_id.clone();
        let slot_key = slot_id.clone();
        let source = item.source.clone();
        let perms = item.required_permissions.clone();
        let timeout = Duration::from_millis(u64::from(
            item.timeout_ms.max(MIN_PROBE_TIMEOUT_MS),
        ));
        let permits = permits.clone();
        let task_id = join_set
            .spawn(async move {
                let Ok(permit) = permits.acquire_owned().await else {
                    return (slot_id, ProbePayload::Failed(AppError::Cancelled));
                };
                let payload = match source {
                    ProbeSource::ReadFiles(paths) => {
                        match tokio::task::spawn_blocking(move || {
                            let _permit = permit;
                            read_files_local(&paths, &perms)
                        })
                        .await
                        {
                            Ok(blobs) => ProbePayload::Files(blobs),
                            Err(e) => ProbePayload::Failed(AppError::Internal(e.to_string())),
                        }
                    }
                    ProbeSource::ExecCmd(cmd) => {
                        let _permit = permit;
                        run_local_probe_cmd(&cmd, timeout).await
                    }
                };
                (slot_id, payload)
            })
            .id();
        task_slots.insert(task_id, slot_key);
    }
    let mut slot_payloads = std::collections::HashMap::with_capacity(plan.items.len());
    while let Some(joined) = join_set.join_next().await {
        match joined {
            Ok((slot_id, payload)) => {
                slot_payloads.insert(slot_id, payload);
            }
            Err(join_err) => {
                if let Some(slot_id) = task_slots.remove(&join_err.id()) {
                    log::warn!("local probe task aborted for slot {slot_id}: {join_err}");
                    slot_payloads.insert(
                        slot_id,
                        ProbePayload::Failed(AppError::Internal(format!(
                            "probe task failed: {join_err}"
                        ))),
                    );
                } else {
                    log::warn!("local probe task aborted: {join_err}");
                }
            }
        }
    }

    Ok(fan_out_and_parse(
        mgr,
        &plan,
        &slot_payloads,
        &target_id,
        excluded_set.as_ref(),
        host_cb,
    )
    .await)
}

/// Drops probe scheduler timing state for a removed or reconfigured target.
pub async fn plugin_probes_remove_target(target_id: String) {
    if let Ok(mgr) = get_manager().await {
        mgr.remove_probe_target(&target_id);
    }
}

/// Validated image asset read from a plugin's packaged `.fsba` or dev dir.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginAsset {
    pub bytes: Vec<u8>,
    pub mime: String,
}

/// Reads a bounded, validated image asset (`asset://...` or `manifest.icon`)
/// from an installed `.fsba` package or mounted dev directory.
pub async fn plugin_read_asset(
    plugin_id: String,
    path: String,
) -> Result<PluginAsset, PluginBridgeError> {
    let mgr = get_manager().await?;
    let (bytes, mime) = tokio::task::spawn_blocking(move || mgr.read_asset(&plugin_id, &path))
        .await
        .map_err(|e| PluginBridgeError::Io { detail: e.to_string() })?
        .map_err(PluginBridgeError::from)?;
    Ok(PluginAsset { bytes, mime })
}

/// Validates a declarative native UI JSON tree against `sbm_app_runtime::ui`
/// depth, node-count, and payload-size bounds, returning canonical JSON.
#[frb(sync)]
pub fn plugin_validate_ui_json(json_str: String) -> Result<String, PluginBridgeError> {
    let tree = parse_ui_tree_str(&json_str)
        .map_err(|detail| PluginBridgeError::InvalidUiTree { detail })?;
    serde_json::to_string(&tree).map_err(|e| PluginBridgeError::InvalidUiTree { detail: e.to_string() })
}

/// Returns the non-root single-RTT dependency probe script for [plugin_id],
/// or `None` when the plugin declares no `manifest.dependencies`.
pub async fn plugin_deps_probe_script(
    plugin_id: String,
) -> Result<Option<String>, PluginBridgeError> {
    let mgr = get_manager().await?;
    let (_, deps) = mgr.dependencies(&plugin_id)?;
    if deps.is_empty() {
        return Ok(None);
    }
    let script = sbm_app_runtime::deps::build_probe_script(&deps)
        .map_err(|detail| PluginBridgeError::InvalidManifest { detail })?;
    Ok(Some(script))
}

/// Parses stdout from [`plugin_deps_probe_script`] into a canonical
/// `sbm_app_runtime::deps::DepCheckReport` JSON payload.
pub async fn plugin_deps_parse_probe(
    plugin_id: String,
    stdout: String,
    locale: String,
) -> Result<String, PluginBridgeError> {
    let mgr = get_manager().await?;
    let (_, deps) = mgr.dependencies(&plugin_id)?;
    let report = sbm_app_runtime::deps::parse_probe_output(&deps, &stdout, &locale)
        .map_err(|detail| PluginBridgeError::InvalidArguments { detail })?;
    serde_json::to_string(&report)
        .map_err(|e| PluginBridgeError::Io { detail: e.to_string() })
}

/// Plans a dependency installation command and (when automated install is
/// allowed) a verified non-interactive root script for [selected_tools].
///
/// Automated scripts are always re-verified strictly against the loaded
/// manifest's validated dependencies AND against `report` status (`Missing`),
/// and when `expected_generation` is provided, refused if the plugin reloaded
/// or updated after the user reviewed the dependency dialog.
pub async fn plugin_deps_plan_install(
    plugin_id: String,
    report_json: String,
    selected_tools: Vec<String>,
    require_auto: bool,
    expected_generation: Option<u64>,
) -> Result<String, PluginBridgeError> {
    let mgr = get_manager().await?;
    let (generation, deps) = mgr.dependencies(&plugin_id)?;
    if let Some(expected) = expected_generation {
        if generation != expected {
            return Err(PluginBridgeError::InvalidArguments {
                detail: "plugin updated since dependency preview; reopen dependencies to review".into(),
            });
        }
    }
    let report: sbm_app_runtime::deps::DepCheckReport = serde_json::from_str(&report_json)
        .map_err(|e| PluginBridgeError::InvalidArguments { detail: e.to_string() })?;
    // Always validate against `report` first so `Outdated` and `Installed` tools
    // can never be passed into an automated install plan.
    let preview = sbm_app_runtime::deps::plan_install(&report, &selected_tools)
        .map_err(|detail| PluginBridgeError::InvalidArguments { detail })?;
    let plan = if require_auto {
        if !preview.can_auto_install {
            return Err(PluginBridgeError::InvalidArguments {
                detail: "selected dependencies require manual installation".into(),
            });
        }
        sbm_app_runtime::deps::plan_auto_install_from_manifest(
            &deps,
            &report.host,
            &selected_tools,
        )
        .map_err(|detail| PluginBridgeError::InvalidArguments { detail })?
    } else if preview.can_auto_install {
        sbm_app_runtime::deps::plan_auto_install_from_manifest(
            &deps,
            &report.host,
            &selected_tools,
        )
        .map_err(|detail| PluginBridgeError::InvalidArguments { detail })?
    } else {
        preview
    };
    serde_json::to_string(&plan)
        .map_err(|e| PluginBridgeError::Io { detail: e.to_string() })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_declarative_ui_json() {
        let ok = plugin_validate_ui_json(
            r#"{"type":"column","children":[{"type":"stat","label":"CPU","value":"10%"},{"type":"listTile","title":"Go","leadingIcon":"refresh","actionId":"go"}]}"#.into(),
        );
        assert!(ok.is_ok());
        assert!(ok.unwrap().contains("leadingIcon"));
        let bad = plugin_validate_ui_json(r#"{"type":"unknownWidget"}"#.into());
        assert!(matches!(bad, Err(PluginBridgeError::InvalidUiTree { .. })));
    }
}
