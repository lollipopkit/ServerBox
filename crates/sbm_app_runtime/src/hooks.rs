//! Typed host lifecycle hooks for `sbm:app/hooks@0.1.0`.

use std::collections::{HashMap, VecDeque};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use wasmtime::component::Val;

use crate::runtime::{AppError, InvokeError};
use crate::watch::WATCH_PERMISSION;

/// First wait before `hooks.subscribed()` is asked again after a transient
/// failure; doubled per consecutive failure up to [`DISCOVERY_MAX_BACKOFF`].
pub const DISCOVERY_BASE_BACKOFF: Duration = Duration::from_secs(30);
pub const DISCOVERY_MAX_BACKOFF: Duration = Duration::from_secs(300);

/// Supported lifecycle hook kinds declared by `sbm:app/hooks.subscribed()`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum HookKind {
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

/// The permission a plugin needs to hear what people do on their servers.
pub const EVENTS_PERMISSION: &str = "events";

impl HookKind {
    pub const ALL: [Self; 21] = [
        Self::ServerConnected,
        Self::ServerStatus,
        Self::ServerDisconnected,
        Self::ServerError,
        Self::ServerAdded,
        Self::ServerRemoved,
        Self::SessionOpened,
        Self::SessionClosed,
        Self::CommandFinished,
        Self::TransferFinished,
        Self::ContainerChanged,
        Self::StackChanged,
        Self::AlertFiring,
        Self::AlertResolved,
        Self::AppForeground,
        Self::AppBackground,
        Self::PluginEnabled,
        Self::PluginUpdated,
        Self::PluginDisabling,
        Self::SettingsChanged,
        Self::MetricsChanged,
    ];

    /// The case both `hook-kind` and `hook-event` give it.
    pub const fn wit_name(self) -> &'static str {
        match self {
            Self::ServerConnected => "server-connected",
            Self::ServerStatus => "server-status",
            Self::ServerDisconnected => "server-disconnected",
            Self::ServerError => "server-error",
            Self::ServerAdded => "server-added",
            Self::ServerRemoved => "server-removed",
            Self::SessionOpened => "session-opened",
            Self::SessionClosed => "session-closed",
            Self::CommandFinished => "command-finished",
            Self::TransferFinished => "transfer-finished",
            Self::ContainerChanged => "container-changed",
            Self::StackChanged => "stack-changed",
            Self::AlertFiring => "alert-firing",
            Self::AlertResolved => "alert-resolved",
            Self::AppForeground => "app-foreground",
            Self::AppBackground => "app-background",
            Self::PluginEnabled => "plugin-enabled",
            Self::PluginUpdated => "plugin-updated",
            Self::PluginDisabling => "plugin-disabling",
            Self::SettingsChanged => "settings-changed",
            Self::MetricsChanged => "metrics-changed",
        }
    }

    /// The kind [name] stands for, or `None` for one this host does not know.
    pub fn from_wit_enum(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|k| k.wit_name() == name)
    }

    /// What a plugin has to be approved for to be told of it.
    pub const fn permission(self) -> Option<&'static str> {
        match self {
            Self::SessionOpened
            | Self::SessionClosed
            | Self::CommandFinished
            | Self::TransferFinished
            | Self::ContainerChanged
            | Self::StackChanged
            | Self::AlertFiring
            | Self::AlertResolved => Some(EVENTS_PERMISSION),
            Self::MetricsChanged => Some(WATCH_PERMISSION),
            Self::ServerConnected
            | Self::ServerStatus
            | Self::ServerDisconnected
            | Self::ServerError
            | Self::ServerAdded
            | Self::ServerRemoved
            | Self::AppForeground
            | Self::AppBackground
            | Self::PluginEnabled
            | Self::PluginUpdated
            | Self::PluginDisabling
            | Self::SettingsChanged => None,
        }
    }

    /// Whether a plugin approved for [permissions] may be told of it.
    pub fn allowed(self, permissions: &[String]) -> bool {
        self.permission().is_none_or(|needed| permissions.iter().any(|p| p == needed))
    }

    /// Whether this event is about a single plugin, its lifecycle or its
    /// settings, and must never be broadcast without an explicit target plugin
    /// ID.
    pub const fn is_plugin_own(self) -> bool {
        matches!(self, Self::PluginEnabled | Self::PluginUpdated | Self::PluginDisabling | Self::SettingsChanged)
    }
}

/// Payload carried by server lifecycle events.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerEvent {
    pub server_id: String,
    pub transport: String,
}

/// Why a server that was answering no longer is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum DisconnectReason {
    Closed,
    Edited,
    Failed,
}

impl DisconnectReason {
    const fn wit_name(self) -> &'static str {
        match self {
            Self::Closed => "closed",
            Self::Edited => "edited",
            Self::Failed => "failed",
        }
    }
}

/// What kept a server from being reached or read. A kind and no text: an
/// error's own words may name hosts, accounts and commands.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ServerErrorKind {
    Unreachable,
    Authentication,
    Verification,
    Interaction,
    Configuration,
    Status,
}

impl ServerErrorKind {
    const fn wit_name(self) -> &'static str {
        match self {
            Self::Unreachable => "unreachable",
            Self::Authentication => "authentication",
            Self::Verification => "verification",
            Self::Interaction => "interaction",
            Self::Configuration => "configuration",
            Self::Status => "status",
        }
    }
}

/// What was done to a container or a web app, or became of it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TargetChange {
    pub server_id: String,
    pub target: String,
    pub action: String,
    pub ok: bool,
}

/// An alert rule and the reading it fired on.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AlertEvent {
    pub server_id: String,
    pub rule: String,
    pub metric: String,
    pub value: String,
    pub threshold: String,
}

/// The version of the plugin an event is of, and the one before.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct VersionChange {
    pub previous: Option<String>,
    pub version: String,
}

/// Typed lifecycle event delivered to `sbm:app/hooks.on-event`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "kebab-case", rename_all_fields = "camelCase")]
pub enum HookEvent {
    ServerConnected(ServerEvent),
    ServerStatus(ServerEvent),
    ServerDisconnected { server_id: String, reason: DisconnectReason },
    ServerError { server_id: String, error: ServerErrorKind },
    ServerAdded { server_id: String },
    ServerRemoved { server_id: String },
    SessionOpened { server_id: Option<String> },
    SessionClosed { server_id: Option<String> },
    CommandFinished { server_id: Option<String>, exit_code: Option<i32>, duration_ms: Option<u64> },
    TransferFinished { from_server: Option<String>, to_server: Option<String>, directory: bool, ok: bool },
    ContainerChanged(TargetChange),
    StackChanged(TargetChange),
    AlertFiring(AlertEvent),
    AlertResolved(AlertEvent),
    AppForeground,
    AppBackground,
    PluginEnabled(VersionChange),
    PluginUpdated(VersionChange),
    PluginDisabling(VersionChange),
    SettingsChanged { keys: Vec<String> },
    MetricsChanged { server_id: String, keys: Vec<String> },
}

impl HookEvent {
    pub const fn kind(&self) -> HookKind {
        match self {
            Self::ServerConnected(_) => HookKind::ServerConnected,
            Self::ServerStatus(_) => HookKind::ServerStatus,
            Self::ServerDisconnected { .. } => HookKind::ServerDisconnected,
            Self::ServerError { .. } => HookKind::ServerError,
            Self::ServerAdded { .. } => HookKind::ServerAdded,
            Self::ServerRemoved { .. } => HookKind::ServerRemoved,
            Self::SessionOpened { .. } => HookKind::SessionOpened,
            Self::SessionClosed { .. } => HookKind::SessionClosed,
            Self::CommandFinished { .. } => HookKind::CommandFinished,
            Self::TransferFinished { .. } => HookKind::TransferFinished,
            Self::ContainerChanged { .. } => HookKind::ContainerChanged,
            Self::StackChanged { .. } => HookKind::StackChanged,
            Self::AlertFiring { .. } => HookKind::AlertFiring,
            Self::AlertResolved { .. } => HookKind::AlertResolved,
            Self::AppForeground => HookKind::AppForeground,
            Self::AppBackground => HookKind::AppBackground,
            Self::PluginEnabled(_) => HookKind::PluginEnabled,
            Self::PluginUpdated(_) => HookKind::PluginUpdated,
            Self::PluginDisabling(_) => HookKind::PluginDisabling,
            Self::SettingsChanged { .. } => HookKind::SettingsChanged,
            Self::MetricsChanged { .. } => HookKind::MetricsChanged,
        }
    }
}

/// Events of one kind a plugin is told of in [`RATE_WINDOW`]: what people do
/// comes slower, and what a script does in a loop is not worth an instance each.
pub const RATE_MAX: usize = 30;
pub const RATE_WINDOW: Duration = Duration::from_secs(60);

/// Holds what people do ([`EVENTS_PERMISSION`]) to [`RATE_MAX`], by plugin and
/// kind. The other kinds have bounds of their own.
#[derive(Debug, Default)]
pub struct HookRate(HashMap<String, HashMap<HookKind, VecDeque<Instant>>>);

impl HookRate {
    /// Whether [plugin] may be told of another [kind] at [now], counted when so.
    pub fn allow(&mut self, plugin: &str, kind: HookKind, now: Instant) -> bool {
        if kind.permission() != Some(EVENTS_PERMISSION) {
            return true;
        }
        let per_kind = match self.0.get_mut(plugin) {
            Some(map) => map,
            None => self.0.entry(plugin.to_string()).or_default(),
        };
        let told = per_kind.entry(kind).or_default();
        while told.front().is_some_and(|at| now.saturating_duration_since(*at) >= RATE_WINDOW) {
            told.pop_front();
        }
        let allowed = told.len() < RATE_MAX;
        if allowed {
            told.push_back(now);
        }
        allowed
    }

    pub fn forget(&mut self, plugin: &str) {
        self.0.remove(plugin);
    }
}

/// Decodes `list<hook-kind>` returned by `sbm:app/hooks.subscribed()`. A kind
/// this host does not know (a plugin built against a newer contract) is
/// skipped, so the plugin still gets the events this host does send.
pub fn decode_subscribed_hooks_val(val: &Val) -> Result<Vec<HookKind>, String> {
    let Val::List(items) = val else {
        return Err("hooks.subscribed did not return list<hook-kind>".into());
    };
    let mut out = Vec::with_capacity(items.len());
    for item in items {
        let Val::Enum(name) = item else {
            return Err("hook-kind must be an enum".into());
        };
        if let Some(kind) = HookKind::from_wit_enum(name)
            && !out.contains(&kind)
        {
            out.push(kind);
        }
    }
    Ok(out)
}

/// What a `hooks.subscribed()` answer settles on for this plugin generation:
/// its kinds, none for a deterministic failure (a trap, its own refusal), or
/// `None` when the failure is transient and it should be asked again after
/// [`discovery_backoff`].
pub fn settle_subscription(answer: Result<Vec<HookKind>, InvokeError>) -> Option<Vec<HookKind>> {
    match answer {
        Ok(kinds) => Some(kinds),
        Err(InvokeError::App(
            AppError::Unavailable(_) | AppError::DeadlineExceeded | AppError::Cancelled,
        )) => None,
        Err(InvokeError::App(_) | InvokeError::Trap(_) | InvokeError::InvalidArguments(_)) => {
            Some(Vec::new())
        }
        Err(_) => None,
    }
}

/// How long to wait after the [failures]th consecutive transient failure of
/// `hooks.subscribed()`.
pub fn discovery_backoff(failures: u32) -> Duration {
    let shift = failures.saturating_sub(1).min(4);
    DISCOVERY_BASE_BACKOFF
        .saturating_mul(1u32 << shift)
        .min(DISCOVERY_MAX_BACKOFF)
}

/// Encodes a [`HookEvent`] into the WIT `Val` expected by `sbm:app/hooks.on-event`.
pub fn encode_hook_event_val(event: &HookEvent) -> Val {
    let text = |s: &str| Val::String(s.to_string());
    let maybe = |s: &Option<String>| Val::Option(s.as_deref().map(|s| Box::new(text(s))));
    let target = |c: &TargetChange| {
        vec![("server-id", text(&c.server_id)), ("target", text(&c.target)), ("action", text(&c.action)), ("ok", Val::Bool(c.ok))]
    };
    let alert = |a: &AlertEvent| {
        vec![
            ("server-id", text(&a.server_id)),
            ("rule", text(&a.rule)),
            ("metric", text(&a.metric)),
            ("value", text(&a.value)),
            ("threshold", text(&a.threshold)),
        ]
    };
    let list = |items: &[String]| Val::List(items.iter().map(|item| text(item)).collect());
    let version = |v: &VersionChange| vec![("previous", maybe(&v.previous)), ("version", text(&v.version))];
    // In the records' own order.
    let fields = match event {
        HookEvent::ServerConnected(ev) | HookEvent::ServerStatus(ev) => {
            vec![("server-id", text(&ev.server_id)), ("transport", text(&ev.transport))]
        }
        HookEvent::ServerDisconnected { server_id, reason } => {
            vec![("server-id", text(server_id)), ("reason", Val::Enum(reason.wit_name().into()))]
        }
        HookEvent::ServerError { server_id, error } => {
            vec![("server-id", text(server_id)), ("kind", Val::Enum(error.wit_name().into()))]
        }
        HookEvent::ServerAdded { server_id } | HookEvent::ServerRemoved { server_id } => {
            vec![("server-id", text(server_id))]
        }
        HookEvent::SessionOpened { server_id } | HookEvent::SessionClosed { server_id } => {
            vec![("server-id", maybe(server_id))]
        }
        HookEvent::CommandFinished { server_id, exit_code, duration_ms } => vec![
            ("server-id", maybe(server_id)),
            ("exit-code", Val::Option(exit_code.map(|c| Box::new(Val::S32(c))))),
            ("duration-ms", Val::Option(duration_ms.map(|d| Box::new(Val::U64(d))))),
        ],
        HookEvent::TransferFinished { from_server, to_server, directory, ok } => vec![
            ("from-server", maybe(from_server)),
            ("to-server", maybe(to_server)),
            ("directory", Val::Bool(*directory)),
            ("ok", Val::Bool(*ok)),
        ],
        HookEvent::ContainerChanged(c) | HookEvent::StackChanged(c) => target(c),
        HookEvent::AlertFiring(a) | HookEvent::AlertResolved(a) => alert(a),
        HookEvent::AppForeground | HookEvent::AppBackground => {
            return Val::Variant(event.kind().wit_name().into(), None);
        }
        HookEvent::PluginEnabled(v) | HookEvent::PluginUpdated(v) | HookEvent::PluginDisabling(v) => version(v),
        HookEvent::SettingsChanged { keys } => {
            vec![("keys", list(keys))]
        }
        HookEvent::MetricsChanged { server_id, keys } => vec![("server-id", text(server_id)), ("keys", list(keys))],
    };
    let fields = fields.into_iter().map(|(name, val)| (name.to_string(), val)).collect();
    Val::Variant(event.kind().wit_name().into(), Some(Box::new(Val::Record(fields))))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_and_dedups_subscribed_hooks() {
        let val = Val::List(vec![
            Val::Enum("server-connected".into()),
            Val::Enum("server-status".into()),
            Val::Enum("server-connected".into()),
        ]);
        assert_eq!(
            decode_subscribed_hooks_val(&val).unwrap(),
            vec![HookKind::ServerConnected, HookKind::ServerStatus]
        );
    }

    #[test]
    fn a_kind_of_a_newer_contract_is_skipped() {
        let val = Val::List(vec![
            Val::Enum("server-of-tomorrow".into()),
            Val::Enum("server-status".into()),
        ]);
        assert_eq!(
            decode_subscribed_hooks_val(&val).unwrap(),
            vec![HookKind::ServerStatus]
        );
        assert!(decode_subscribed_hooks_val(&Val::List(vec![Val::Bool(true)])).is_err());
    }

    #[test]
    fn a_transient_discovery_failure_is_asked_again_and_a_trap_is_not() {
        let kinds = vec![HookKind::ServerStatus];
        assert_eq!(settle_subscription(Ok(kinds.clone())), Some(kinds));
        assert_eq!(settle_subscription(Err(InvokeError::DeadlineExceeded)), None);
        assert_eq!(settle_subscription(Err(InvokeError::App(AppError::Unavailable("busy".into())))), None);
        assert_eq!(settle_subscription(Err(InvokeError::Trap("unreachable".into()))), Some(Vec::new()));
        assert_eq!(
            settle_subscription(Err(InvokeError::App(AppError::PermissionDenied("process".into())))),
            Some(Vec::new())
        );
        assert_eq!(discovery_backoff(1), DISCOVERY_BASE_BACKOFF);
        assert_eq!(discovery_backoff(2), DISCOVERY_BASE_BACKOFF * 2);
        assert_eq!(discovery_backoff(u32::MAX), DISCOVERY_MAX_BACKOFF);
    }

    #[test]
    fn what_people_do_needs_the_permission_and_comes_at_a_bounded_rate() {
        let granted = vec![EVENTS_PERMISSION.to_string()];
        assert!(HookKind::ServerStatus.allowed(&[]) && HookKind::PluginEnabled.allowed(&[]));
        assert!(!HookKind::CommandFinished.allowed(&[]) && HookKind::CommandFinished.allowed(&granted));

        let mut rate = HookRate::default();
        let t0 = Instant::now();
        for _ in 0..RATE_MAX {
            assert!(rate.allow("a.b", HookKind::CommandFinished, t0));
        }
        assert!(!rate.allow("a.b", HookKind::CommandFinished, t0));
        // Another kind, another plugin and a kind of the host's own go on.
        assert!(rate.allow("a.b", HookKind::SessionOpened, t0));
        assert!(rate.allow("c.d", HookKind::CommandFinished, t0));
        // Bounded for each server where they come from, so not by how many there are.
        for kind in [HookKind::ServerStatus, HookKind::MetricsChanged] {
            assert!((0..RATE_MAX * 2).all(|_| rate.allow("a.b", kind, t0)));
        }
        assert!(rate.allow("a.b", HookKind::CommandFinished, t0 + RATE_WINDOW));
    }

    #[test]
    fn encodes_hook_event_variant() {
        let ev = HookEvent::ServerConnected(ServerEvent {
            server_id: "srv-1".into(),
            transport: "ssh".into(),
        });
        assert_eq!(ev.kind(), HookKind::ServerConnected);
        let Val::Variant(tag, Some(inner)) = encode_hook_event_val(&ev) else {
            panic!("expected variant");
        };
        assert_eq!(tag, "server-connected");
        let Val::Record(fields) = inner.as_ref() else {
            panic!("expected record");
        };
        assert_eq!(fields[0], ("server-id".into(), Val::String("srv-1".into())));
        assert_eq!(fields[1], ("transport".into(), Val::String("ssh".into())));
    }
}
