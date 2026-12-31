//! `sbm:app/hooks` for Monitor-installed Wasm apps: the machine this agent
//! runs on is the one server, told of as `local` over `local` (the target its
//! metrics and probes use too).
//!
//! - `server-connected`: the first sample after the agent started or after a
//!   sample failed, and once to an app approved or replaced since.
//! - `server-status`: a sample was taken, at most every
//!   [`STATUS_MIN_INTERVAL`] per app.
//! - `server-disconnected` and `server-error`: a sample failed, once until one
//!   succeeds; the first only when there was a connection to lose.
//!
//! What is not a sample's is told as it happens ([`tell`]): containers, web apps
//! and alert rules to the apps with the `events` permission, at a bounded rate,
//! and an app's own changes to itself. The rest of the kinds are the App's.
//!
//! Best effort, as in the App: an event is delivered once and a failure is
//! logged. An app runs one hook at a time ([`Hooks::queue`]) and each app on its
//! own, so a slow hook holds back neither the monitoring loop nor another app; a
//! visit ends with the app's lifecycle epoch (removed, replaced, approved again).

use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::{Duration, Instant};

use sbm_app_runtime::hooks::{
    AlertEvent, DisconnectReason, HookEvent, HookKind, HookRate, ServerErrorKind, ServerEvent, TargetChange,
    discovery_backoff,
};
use sbm_app_runtime::package::Manifest;
use tokio::sync::{Mutex, OwnedMutexGuard, watch};
use tokio::task::JoinSet;

use crate::api::app_backend::{Approved, approved};
use crate::api::server::AppState;
use crate::apps::runtime::{Backend, Ctx, Grant};
use crate::monitoring::rules::Firing;
use crate::utils::lock::LockExt;

/// The App's throttle of the same event (`PluginHookDispatcher`).
pub const STATUS_MIN_INTERVAL: Duration = Duration::from_secs(10);

/// How long an app being removed has for `plugin-disabling`.
pub const LAST_CALL: Duration = Duration::from_secs(3);

/// How many events may wait for an app that is still running a hook; more are
/// dropped.
const QUEUE_MAX: usize = 32;

/// The one server an agent has, and how it is reached.
pub(super) const LOCAL: &str = "local";

/// How the machine's samples go, as the apps are told of it.
#[derive(Clone, Copy, Default, PartialEq, Eq)]
enum Machine {
    /// None taken yet.
    #[default]
    Unknown,
    Up,
    Down,
}

/// How often each of these began, so an app is told of each once.
#[derive(Clone, Copy, Default)]
struct Turns {
    machine: Machine,
    connections: u64,
    /// Connections lost, and failures whether or not there was one.
    losses: u64,
    failures: u64,
}

/// What is known of one app since it was last approved or replaced.
#[derive(Default)]
struct AppHooks {
    /// The kinds it subscribed to, once it answered.
    kinds: Option<Vec<HookKind>>,
    /// Consecutive transient failures to learn them, and when to ask again.
    attempts: u32,
    retry_at: Option<Instant>,
    /// The turns it was last told of: 0 for none.
    connection: u64,
    loss: u64,
    failure: u64,
    status_at: Option<Instant>,
}

impl AppHooks {
    /// The kinds due, in the order they are told.
    fn due(&self, turns: Turns, now: Instant) -> Vec<HookKind> {
        let Some(kinds) = &self.kinds else { return Vec::new() };
        let status_due = self
            .status_at
            .is_none_or(|at| now.saturating_duration_since(at) >= STATUS_MIN_INTERVAL);
        let due = match turns.machine {
            Machine::Unknown => return Vec::new(),
            Machine::Up => [
                (HookKind::ServerConnected, self.connection != turns.connections),
                (HookKind::ServerStatus, status_due),
            ],
            Machine::Down => [
                (HookKind::ServerDisconnected, self.loss != turns.losses),
                (HookKind::ServerError, self.failure != turns.failures),
            ],
        };
        due.into_iter().filter(|(k, due)| *due && kinds.contains(k)).map(|(k, _)| k).collect()
    }

    fn worth_a_visit(&self, turns: Turns, now: Instant) -> bool {
        match self.kinds {
            Some(_) => !self.due(turns, now).is_empty(),
            None => self.retry_at.is_none_or(|at| now >= at),
        }
    }
}

/// `sbm:app/hooks` dispatch state, in [`super::Apps`].
#[derive(Default)]
pub struct Hooks {
    turns: Turns,
    apps: HashMap<String, AppHooks>,
    /// Apps being visited. Apart from `apps`: a visit outlives a
    /// [`Hooks::forget`] until it notices.
    visiting: HashSet<String>,
    /// Apps currently running a `tell_metric_changes` pass so high-frequency
    /// sampling ticks cannot pile up in the per-app hook queue.
    visiting_metrics: HashSet<String>,
    /// What an app's hooks wait in for the one before: one holder of the lock or
    /// waiting for it is one reference beside this one.
    queues: HashMap<String, Arc<Mutex<()>>>,
    rate: HookRate,
}

impl Hooks {
    fn sampled(&mut self, ok: bool) {
        let turns = &mut self.turns;
        match (ok, turns.machine) {
            (true, Machine::Up) | (false, Machine::Down) => {}
            (true, _) => {
                turns.machine = Machine::Up;
                turns.connections += 1;
            }
            (false, was) => {
                turns.machine = Machine::Down;
                turns.failures += 1;
                if was == Machine::Up {
                    turns.losses += 1;
                }
            }
        }
    }

    /// [app_id] was approved, replaced or removed: subscribed and told anew.
    pub fn forget(&mut self, app_id: &str) {
        self.apps.remove(app_id);
        self.rate.forget(app_id);
        self.queues.retain(|_, q| Arc::strong_count(q) > 1);
    }

    /// Where [app_id]'s next hook waits, unless too many do. `force` bypasses
    /// the queue cap for lifecycle teardown (`PluginDisabling`) while still
    /// serializing against in-flight hooks for the same app.
    fn queue(&mut self, app_id: &str, force: bool) -> Option<Arc<Mutex<()>>> {
        let queue = self.queues.entry(app_id.to_string()).or_default();
        // `strong_count` counts the map entry (1) + active holder (1) + waiters.
        (force || Arc::strong_count(queue) <= QUEUE_MAX + 1).then(|| queue.clone())
    }

    /// Whether [app_id] subscribed to [kind], or is not known not to have.
    fn may_want(&self, app_id: &str, kind: HookKind, now: Instant) -> bool {
        self.apps.get(app_id).is_none_or(|a| match &a.kinds {
            Some(kinds) => kinds.contains(&kind),
            None => a.retry_at.is_none_or(|at| now >= at),
        })
    }

    /// [`Self::forget`] for every app.
    pub fn forget_all(&mut self) {
        self.apps.clear();
        self.rate = HookRate::default();
        self.queues.retain(|_, q| Arc::strong_count(q) > 1);
    }

    fn begin_visit(&mut self, app_id: &str, now: Instant) -> bool {
        let turns = self.turns;
        self.apps.get(app_id).is_none_or(|a| a.worth_a_visit(turns, now))
            && self.visiting.insert(app_id.to_string())
    }

    fn begin_metrics_visit(&mut self, app_id: &str) -> bool {
        self.visiting_metrics.insert(app_id.to_string())
    }

    fn end_metrics_visit(&mut self, app_id: &str) {
        self.visiting_metrics.remove(app_id);
    }

    /// The events due to [app_id], marked as delivered.
    fn claim(&mut self, app_id: &str, now: Instant) -> Vec<HookKind> {
        let turns = self.turns;
        let Some(app) = self.apps.get_mut(app_id) else { return Vec::new() };
        let due = app.due(turns, now);
        for kind in &due {
            match kind {
                HookKind::ServerConnected => app.connection = turns.connections,
                HookKind::ServerStatus => app.status_at = Some(now),
                HookKind::ServerDisconnected => app.loss = turns.losses,
                HookKind::ServerError => app.failure = turns.failures,
                _ => {}
            }
        }
        due
    }

    fn mark_status_sent(&mut self, app_id: &str, sent_at: Instant) {
        if let Some(app) = self.apps.get_mut(app_id) {
            app.status_at = Some(app.status_at.map_or(sent_at, |prev| prev.max(sent_at)));
        }
    }

    fn learned(&mut self, app_id: &str, kinds: Option<Vec<HookKind>>, now: Instant) {
        // A connection lost before the app was here is not its to hear of.
        let losses = self.turns.losses;
        let app = self
            .apps
            .entry(app_id.to_string())
            .or_insert_with(|| AppHooks { loss: losses, ..Default::default() });
        if kinds.is_some() {
            app.attempts = 0;
            app.retry_at = None;
        } else {
            app.attempts = app.attempts.saturating_add(1);
            app.retry_at = Some(now + discovery_backoff(app.attempts));
        }
        app.kinds = kinds;
    }
}

struct Visit {
    state: Arc<AppState>,
    app_id: String,
    epoch: u64,
}

/// Ends the one visit [`Hooks::begin_visit`] allowed.
struct Visiting(Arc<AppState>, String);

impl Drop for Visiting {
    fn drop(&mut self) {
        self.0.apps.hooks.locked().visiting.remove(&self.1);
    }
}

/// Holds an app's serial hook lock and prunes its idle queue entry once released.
struct Turn {
    state: Arc<AppState>,
    app_id: String,
    _guard: Option<OwnedMutexGuard<()>>,
}

impl Drop for Turn {
    fn drop(&mut self) {
        self._guard.take();
        let mut hooks = self.state.apps.hooks.locked();
        if hooks.queues.get(&self.app_id).is_some_and(|q| Arc::strong_count(q) == 1) {
            hooks.queues.remove(&self.app_id);
        }
    }
}

impl Visit {
    fn of(state: &Arc<AppState>, app_id: String) -> Self {
        // Before the app is asked for being halted and its package read: a
        // withdrawal or a replacement meanwhile ends the visit.
        let epoch = state.apps.probe_app_epoch(&app_id);
        Self { state: state.clone(), app_id, epoch }
    }

    fn current(&self) -> bool {
        self.state.apps.probe_app_epoch(&self.app_id) == self.epoch
    }

    fn alive(&self) -> bool {
        self.current() && !self.state.apps.halted(&self.app_id)
    }

    /// Runs [f] on the hook state while the app is still the one visited.
    /// `Apps::remove_plugin_probes` ends the epoch before it calls
    /// [`Hooks::forget`], so nothing of a replaced app is left behind.
    fn update<T>(&self, f: impl FnOnce(&mut Hooks) -> T) -> Option<T> {
        let mut hooks = self.state.apps.hooks.locked();
        self.current().then(|| f(&mut hooks))
    }

    /// The approved app and its loaded component; none, and asked again later,
    /// when it does not load.
    async fn load(&self, now: Instant) -> Option<(Approved, Arc<Backend>)> {
        if !self.alive() {
            return None;
        }
        let app = match approved(&self.state, &self.app_id).await {
            Ok(app) => app?,
            Err(e) => {
                tracing::warn!(app = %self.app_id, "hooks: {e}");
                return None;
            }
        };
        if !self.alive() {
            return None;
        }
        let blobs = self.state.blobs.clone();
        let sha = app.sha256.clone();
        match self.state.apps.backend_if_epoch(&self.app_id, &app.sha256, self.epoch, move || blobs.read_blocking(&sha).ok().flatten()).await {
            Ok(backend) => Some((app, backend)),
            Err(e) => {
                if self.alive() {
                    tracing::warn!(app = %self.app_id, "hooks: app backend: {e}");
                    self.update(|h| h.learned(&self.app_id, None, now));
                }
                None
            }
        }
    }

    /// The kinds the app subscribed to, asked once and kept. Under a hook slot.
    async fn kinds(&self, backend: &Backend, cancel: &watch::Receiver<bool>, now: Instant) -> Vec<HookKind> {
        let (known, retry_at) = {
            let hooks = self.state.apps.hooks.locked();
            hooks
                .apps
                .get(&self.app_id)
                .map_or((None, None), |a| (a.kinds.clone(), a.retry_at))
        };
        if let Some(kinds) = known {
            return kinds;
        }
        if retry_at.is_some_and(|at| now.max(Instant::now()) < at) || !self.alive() {
            return Vec::new();
        }
        let kinds = if backend.has_hooks() {
            backend.hooks_subscribed(&self.state, &self.app_id, self.epoch, cancel.clone()).await
        } else {
            Some(Vec::new())
        };
        if kinds.is_none() {
            tracing::warn!(app = %self.app_id, "hooks.subscribed failed, asked again later");
        }
        self.update(|h| h.learned(&self.app_id, kinds.clone(), now.max(Instant::now())));
        kinds.unwrap_or_default()
    }

    async fn deliver(
        &self,
        app: &Approved,
        backend: &Backend,
        event: &HookEvent,
        cancel: &watch::Receiver<bool>,
    ) -> bool {
        let ctx = Ctx::for_hook(self.grant(app), self.epoch);
        match backend.invoke_hook(event, ctx, cancel.clone()).await {
            Ok(()) => true,
            Err(e) => {
                tracing::warn!(app = %self.app_id, hook = ?event.kind(), "hook failed: {e:?}");
                false
            }
        }
    }

    /// The app's turn, held for as long as its hooks run; none when too many
    /// wait for it.
    async fn turn(&self, force: bool) -> Option<Turn> {
        let Some(queue) = self.state.apps.hooks.locked().queue(&self.app_id, force) else {
            tracing::warn!(app = %self.app_id, "hook dropped: {QUEUE_MAX} wait already");
            return None;
        };
        // Attach the cleanup guard before `.await` so even a cancelled waiter
        // prunes the queue entry once no other reference remains.
        let mut turn = Turn { state: self.state.clone(), app_id: self.app_id.clone(), _guard: None };
        turn._guard = Some(queue.lock_owned().await);
        Some(turn)
    }

    async fn run(&self, now: Instant) {
        let Some(cancel) = self.state.apps.background_cancel_rx_if_epoch(&self.app_id, self.epoch) else {
            return;
        };
        let Some((app, backend)) = self.load(now).await else { return };
        let Some(_turn) = self.turn(false).await else { return };
        if !self.alive() {
            return;
        }
        // Each call holds an instance, so the slot is taken for all of them.
        let Ok(_slot) = self.state.apps.hook_slots.acquire().await else { return };
        if !self.alive() {
            return;
        }
        self.kinds(&backend, &cancel, now).await;
        for kind in self.update(|h| h.claim(&self.app_id, now)).unwrap_or_default() {
            if !self.alive() {
                return;
            }
            if let Some(event) = event(kind) {
                if kind == HookKind::ServerStatus {
                    let sent_at = now.max(Instant::now());
                    self.update(|h| h.mark_status_sent(&self.app_id, sent_at));
                }
                self.deliver(&app, &backend, &event, &cancel).await;
            }
        }
    }

    /// Delivers [event], when the app subscribed to it and may hear it.
    async fn tell(&self, event: &HookEvent, now: Instant) {
        let kind = event.kind();
        let Some(cancel) = self.state.apps.background_cancel_rx_if_epoch(&self.app_id, self.epoch) else {
            return;
        };
        let Some((app, backend)) = self.load(now).await else { return };
        if !kind.allowed(&app.permissions) {
            return;
        }
        let Some(_turn) = self.turn(kind == HookKind::PluginDisabling).await else { return };
        if !self.alive() {
            return;
        }
        let Ok(_slot) = self.state.apps.hook_slots.acquire().await else { return };
        if !self.alive() {
            return;
        }
        if !self.kinds(&backend, &cancel, now).await.contains(&kind) || !self.alive() {
            return;
        }
        if self.update(|h| h.rate.allow(&self.app_id, kind, Instant::now())) == Some(true)
            && self.alive()
        {
            self.deliver(&app, &backend, event, &cancel).await;
        }
    }

    /// Computes watched metric deltas and delivers `MetricsChanged` only after
    /// verifying approval, `status` permission, queue/slot admission, and hook
    /// subscription so unsubscribed/uninstalled apps never leave orphan watch
    /// state or drop deltas on queue contention.
    async fn tell_metrics(&self, patterns: &[String], watch_epoch: u64, now: Instant) {
        let kind = HookKind::MetricsChanged;
        let Some(cancel) = self.state.apps.background_cancel_rx_if_epoch(&self.app_id, self.epoch) else {
            return;
        };
        let Some((app, backend)) = self.load(now).await else { return };
        if !kind.allowed(&app.permissions) {
            return;
        }
        let Some(_turn) = self.turn(false).await else { return };
        if !self.alive() {
            return;
        }
        let Ok(_slot) = self.state.apps.hook_slots.acquire().await else { return };
        if !self.alive() {
            return;
        }
        if !self.kinds(&backend, &cancel, now).await.contains(&kind) || !self.alive() {
            return;
        }
        let Some(pending) = self.state.apps.metrics.peek_watched_changes(
            &self.app_id,
            watch_epoch,
            LOCAL,
            patterns,
            now,
        ) else {
            return;
        };
        if !self.alive() {
            return;
        }
        let event = HookEvent::MetricsChanged {
            server_id: LOCAL.into(),
            keys: pending.keys().to_vec(),
        };
        if self.deliver(&app, &backend, &event, &cancel).await {
            self.state.apps.metrics.commit_watched_changes(&self.app_id, watch_epoch, pending);
        } else {
            self.state
                .apps
                .metrics
                .note_watch_attempt(&self.app_id, watch_epoch, &pending, now);
        }
    }

    fn grant(&self, app: &Approved) -> Grant {
        Grant {
            state: self.state.clone(),
            app: self.app_id.clone(),
            user: 0,
            permissions: app.permissions.clone(),
            exec_allow: app.exec_allow.clone(),
            http_allow: app.http_allow.clone(),
            settings: app.settings.clone(),
            first_party: app.first_party,
            // The agent itself, over no link.
            reach: Ok(()),
        }
    }
}

/// The event of a [kind] [`AppHooks::due`] gives.
fn event(kind: HookKind) -> Option<HookEvent> {
    let server_id = LOCAL.to_string();
    let server = || ServerEvent { server_id: LOCAL.into(), transport: LOCAL.into() };
    Some(match kind {
        HookKind::ServerConnected => HookEvent::ServerConnected(server()),
        HookKind::ServerStatus => HookEvent::ServerStatus(server()),
        HookKind::ServerDisconnected => {
            HookEvent::ServerDisconnected { server_id, reason: DisconnectReason::Failed }
        }
        HookKind::ServerError => HookEvent::ServerError { server_id, error: ServerErrorKind::Status },
        _ => return None,
    })
}

/// A sample was taken ([ok]) or failed: tells the apps, detached from the
/// monitoring loop.
pub fn spawn_sampled(state: Arc<AppState>, ok: bool) {
    tokio::spawn(async move {
        tokio::join!(sampled_at(&state, ok, Instant::now()), tell_metric_changes(&state, Instant::now()));
    });
}

/// [`spawn_sampled`] at [now], done once every visit it began is.
pub async fn sampled_at(state: &Arc<AppState>, ok: bool, now: Instant) {
    state.apps.hooks.locked().sampled(ok);
    let mut visits = JoinSet::new();
    for app_id in approved_apps(state).await {
        let visit = Visit::of(state, app_id.clone());
        if state.apps.halted(&app_id) || !state.apps.hooks.locked().begin_visit(&app_id, now) {
            continue;
        }
        let visiting = Visiting(state.clone(), app_id);
        visits.spawn(async move {
            let _visiting = visiting;
            visit.run(now).await;
        });
    }
    while visits.join_next().await.is_some() {}
}

/// The approved apps that have a backend.
async fn approved_apps(state: &AppState) -> Vec<String> {
    let ids = sqlx::query_scalar(
        "SELECT p.app_id FROM desk_app_package p \
         JOIN desk_app_file f ON f.app_id = p.app_id AND f.path = 'backend.wasm' \
         WHERE p.approved_permissions IS NOT NULL",
    )
    .fetch_all(&state.db)
    .await;
    ids.unwrap_or_else(|e| {
        tracing::warn!("hooks: {e}");
        Vec::new()
    })
}

/// Tells the apps of [event], detached: what happened does not wait for them.
pub fn spawn_tell(state: Arc<AppState>, event: HookEvent) {
    tokio::spawn(async move { tell(&state, &event, None).await });
}

/// Tells the apps of [event], or [only] one of its own affair; done once each
/// has heard it.
pub async fn tell(state: &Arc<AppState>, event: &HookEvent, only: Option<&str>) {
    if event.kind().is_plugin_own() && only.is_none() {
        return;
    }
    let apps = match only {
        Some(id) => vec![id.to_string()],
        None => approved_apps(state).await,
    };
    let now = Instant::now();
    let mut told = JoinSet::new();
    for app_id in apps {
        let visit = Visit::of(state, app_id.clone());
        if state.apps.halted(&app_id) || !state.apps.hooks.locked().may_want(&app_id, event.kind(), now) {
            continue;
        }
        let event = event.clone();
        told.spawn(async move { visit.tell(&event, now).await });
    }
    while told.join_next().await.is_some() {}
}

struct VisitingMetrics(Arc<AppState>, String);

impl Drop for VisitingMetrics {
    fn drop(&mut self) {
        self.0.apps.hooks.locked().end_metrics_visit(&self.1);
    }
}

/// Tells the apps that watch metrics (`watchMetrics`) of those that changed on
/// this machine; done once each has heard it.
pub async fn tell_metric_changes(state: &Arc<AppState>, now: Instant) {
    let rows: Result<Vec<(String, String, String)>, _> = sqlx::query_as(
        "SELECT p.app_id, p.manifest, p.approved_permissions FROM desk_app_package p \
         JOIN desk_app_file f ON f.app_id = p.app_id AND f.path = 'backend.wasm' \
         WHERE p.approved_permissions IS NOT NULL AND json_extract(p.manifest, '$.watchMetrics') IS NOT NULL",
    )
    .fetch_all(&state.db)
    .await;
    let rows = rows.unwrap_or_else(|e| {
        tracing::warn!("watched metrics: {e}");
        Vec::new()
    });
    let mut told = JoinSet::new();
    for (app_id, manifest, approved_json) in rows {
        let visit = Visit::of(state, app_id.clone());
        let watch_epoch = state.apps.metrics.watch_epoch(&app_id);
        if !visit.alive() || !state.apps.metrics.watch_ready(&app_id, LOCAL, now) {
            continue;
        }
        let Ok(approved_perms) = serde_json::from_str::<Vec<String>>(&approved_json) else { continue };
        if !HookKind::MetricsChanged.allowed(&approved_perms) {
            continue;
        }
        let Ok(manifest) = serde_json::from_str::<Manifest>(&manifest) else { continue };
        if manifest.watch_metrics.is_empty() {
            continue;
        }
        let acquired = {
            let mut hooks = state.apps.hooks.locked();
            hooks.may_want(&app_id, HookKind::MetricsChanged, now) && hooks.begin_metrics_visit(&app_id)
        };
        if !acquired {
            continue;
        }
        let guard = VisitingMetrics(state.clone(), app_id);
        let patterns = manifest.watch_metrics;
        told.spawn(async move {
            let _guard = guard;
            visit.tell_metrics(&patterns, watch_epoch, now).await;
        });
    }
    while told.join_next().await.is_some() {}
}

/// Tells [app_id] of [event] only while its lifecycle epoch still equals
/// [epoch], so a detached lifecycle notification created for one package can
/// never be delivered to a replacement that landed before the task ran.
pub async fn tell_at_epoch(state: &Arc<AppState>, event: &HookEvent, app_id: &str, epoch: u64) {
    let now = Instant::now();
    let visit = Visit { state: state.clone(), app_id: app_id.to_string(), epoch };
    if !visit.alive() || !state.apps.hooks.locked().may_want(app_id, event.kind(), now) {
        return;
    }
    visit.tell(event, now).await;
}

/// What was done to [target] on this machine, or became of it.
pub fn changed(target: &str, action: &str, ok: bool) -> TargetChange {
    TargetChange { server_id: LOCAL.into(), target: target.into(), action: action.into(), ok }
}

/// The rules that [started] and stopped firing.
pub fn spawn_alerts(state: &Arc<AppState>, started: Vec<Firing>, ended: Vec<Firing>) {
    if started.is_empty() && ended.is_empty() {
        return;
    }
    let state = state.clone();
    tokio::spawn(async move {
        let alert = |f: Firing| AlertEvent {
            server_id: LOCAL.into(),
            rule: f.rule,
            // A plugin's metric is told by its name.
            metric: if f.monitor_type == "plugin" { f.matcher } else { f.monitor_type },
            value: f.value,
            threshold: f.threshold,
        };
        let events: Vec<HookEvent> = started
            .into_iter()
            .map(|f| HookEvent::AlertFiring(alert(f)))
            .chain(ended.into_iter().map(|f| HookEvent::AlertResolved(alert(f))))
            .collect();
        let apps = approved_apps(&state).await;
        if apps.is_empty() {
            return;
        }
        let now = Instant::now();
        let mut told = JoinSet::new();
        for event in events {
            for app_id in &apps {
                let visit = Visit::of(&state, app_id.clone());
                if state.apps.halted(app_id)
                    || !state.apps.hooks.locked().may_want(app_id, event.kind(), now)
                {
                    continue;
                }
                let event = event.clone();
                told.spawn(async move { visit.tell(&event, now).await });
            }
        }
        while told.join_next().await.is_some() {}
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use HookKind::{ServerConnected, ServerDisconnected, ServerError, ServerStatus};

    const APP: &str = "acme.notes";

    fn hooks(kinds: &[HookKind]) -> Hooks {
        let mut hooks = Hooks::default();
        hooks.sampled(true);
        hooks.learned(APP, Some(kinds.to_vec()), Instant::now());
        hooks
    }

    #[test]
    fn connected_comes_first_and_once_a_connection() {
        let mut h = hooks(&[ServerStatus, ServerConnected]);
        let t0 = Instant::now();
        assert_eq!(h.claim(APP, t0), [ServerConnected, ServerStatus]);
        h.sampled(true);
        assert_eq!(h.claim(APP, t0), []);
        // Failed twice in a row: one connection lost, one made.
        h.sampled(false);
        h.sampled(false);
        assert_eq!(h.claim(APP, t0), []);
        h.sampled(true);
        assert_eq!(h.claim(APP, t0), [ServerConnected]);
        assert_eq!(h.claim(APP, t0), []);
    }

    #[test]
    fn an_outage_is_told_once_and_a_loss_only_after_a_connection() {
        let t0 = Instant::now();
        let mut h = hooks(&[ServerError, ServerDisconnected]);
        assert_eq!(h.claim(APP, t0), []);
        h.sampled(false);
        assert_eq!(h.claim(APP, t0), [ServerDisconnected, ServerError]);
        h.sampled(false);
        assert_eq!(h.claim(APP, t0), []);

        // An app that comes while it lasts hears that it fails, not that it was lost.
        h.learned("acme.late", Some(vec![ServerDisconnected, ServerError]), t0);
        assert_eq!(h.claim("acme.late", t0), [ServerError]);

        h.sampled(true);
        h.sampled(false);
        assert_eq!(h.claim(APP, t0), [ServerDisconnected, ServerError]);
        assert_eq!(h.claim("acme.late", t0), [ServerDisconnected, ServerError]);

        // Failing since the agent started: nothing was lost.
        let mut h = Hooks::default();
        h.sampled(false);
        h.learned(APP, Some(vec![ServerDisconnected, ServerError]), t0);
        assert_eq!(h.claim(APP, t0), [ServerError]);
    }

    #[test]
    fn status_is_throttled_by_app() {
        let mut h = hooks(&[ServerStatus]);
        h.learned("acme.other", Some(vec![ServerStatus]), Instant::now());
        let t0 = Instant::now();
        assert_eq!(h.claim(APP, t0), [ServerStatus]);
        let soon = t0 + STATUS_MIN_INTERVAL - Duration::from_millis(1);
        assert_eq!(h.claim(APP, soon), []);
        assert_eq!(h.claim("acme.other", soon), [ServerStatus]);
        assert_eq!(h.claim(APP, t0 + STATUS_MIN_INTERVAL), [ServerStatus]);
    }

    #[test]
    fn an_app_is_visited_alone_and_only_for_something() {
        let mut h = Hooks::default();
        h.sampled(true);
        let t0 = Instant::now();
        assert!(h.begin_visit(APP, t0));
        assert!(!h.begin_visit(APP, t0));
        // Replaced while visited: the visit is still the only one.
        h.forget(APP);
        assert!(!h.begin_visit(APP, t0));
        h.visiting.clear();

        // Not learned: left alone until it is asked again.
        h.learned(APP, None, t0);
        assert!(!h.begin_visit(APP, t0));
        assert!(h.begin_visit(APP, t0 + discovery_backoff(1)));
        h.visiting.clear();

        // Subscribed to nothing: never again, until it is replaced.
        h.learned(APP, Some(Vec::new()), t0);
        assert!(!h.begin_visit(APP, t0 + Duration::from_secs(3600)));
        h.forget(APP);
        assert!(h.begin_visit(APP, t0));
    }

    #[tokio::test]
    async fn an_apps_hooks_wait_for_one_another_and_not_without_end() {
        let mut h = Hooks::default();
        let first = h.queue(APP, false).unwrap().lock_owned().await;
        let waiting: Vec<_> = (0..QUEUE_MAX).map(|_| h.queue(APP, false).unwrap()).collect();
        assert!(waiting[0].try_lock().is_err());
        assert!(h.queue(APP, false).is_none());
        // Forced teardown (`PluginDisabling`) still acquires the same queue.
        let forced = h.queue(APP, true).unwrap();
        assert!(forced.try_lock().is_err());
        drop(forced);
        assert!(h.queue("acme.other", false).is_some());

        // Replaced meanwhile: the new one waits for the hook still running.
        h.forget(APP);
        assert!(h.queue(APP, false).is_none());
        drop(waiting);
        drop(first);
        assert!(h.queue(APP, false).unwrap().try_lock().is_ok());
    }

    #[test]
    fn what_is_due_has_an_event() {
        for kind in [ServerConnected, ServerStatus, ServerDisconnected, ServerError] {
            assert_eq!(event(kind).map(|e| e.kind()), Some(kind));
        }
    }
}
