use crate::api::desk::Level;
use crate::api::server::AppState;
use crate::monitoring::rules::Firing;
use crate::utils::lock::LockExt;
use crate::{core::config::{Config, PushConfig}, utils::error::Result};
use futures::StreamExt;
use futures::future::join_all;
use crate::utils::http::Clients;
use reqwest::header::{CONTENT_LENGTH, CONTENT_TYPE, LOCATION, TRANSFER_ENCODING};
use reqwest::{Client, Method, RequestBuilder, Response, StatusCode};
use serde_json::Value;
use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};
use tokio::sync::{Mutex as AsyncMutex, Notify, Semaphore};
use toml::Value as TomlValue;
use tracing::{debug, info, warn};

const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const REQUEST_TIMEOUT: Duration = Duration::from_secs(20);
/// For all of one send: a mail server may stop answering at any step, and
/// lettre bounds none of them but the connecting.
const SEND_TIMEOUT: Duration = Duration::from_secs(60);
const MAX_REDIRECTS: usize = 5;
const MAX_RESPONSE_BYTES: usize = 64 * 1024;
const MAX_CONCURRENT_PUSHES: usize = 4;

fn http_client() -> &'static Clients {
    static CLIENT: OnceLock<Clients> = OnceLock::new();
    CLIENT.get_or_init(|| {
        Clients::build(|| {
            Client::builder()
                .connect_timeout(CONNECT_TIMEOUT)
                .timeout(REQUEST_TIMEOUT)
                // [`send_request`] follows them.
                .redirect(reqwest::redirect::Policy::none())
                .pool_idle_timeout(Duration::from_secs(60))
        })
        .expect("valid push HTTP client configuration")
    })
}

fn push_limit() -> &'static Arc<Semaphore> {
    static LIMIT: OnceLock<Arc<Semaphore>> = OnceLock::new();
    LIMIT.get_or_init(|| Arc::new(Semaphore::new(MAX_CONCURRENT_PUSHES)))
}

async fn response_text_limited(response: reqwest::Response) -> Result<String> {
    let mut stream = response.bytes_stream();
    let mut body = Vec::new();
    while let Some(chunk) = stream.next().await {
        let chunk = chunk?;
        if body.len().saturating_add(chunk.len()) > MAX_RESPONSE_BYTES {
            return Err(crate::utils::error::MonitorError::Push(format!(
                "Push response exceeded {MAX_RESPONSE_BYTES} bytes"
            )));
        }
        body.extend_from_slice(&chunk);
    }
    Ok(String::from_utf8_lossy(&body).into_owned())
}

#[derive(Default)]
struct RateBucket {
    sent: VecDeque<Instant>,
    in_flight: usize,
}

/// Guard holding an in-flight rate-limit slot until the push succeeds (`commit`)
/// or fails/cancels (`Drop`).
pub struct RatePermit<'a> {
    limiter: &'a PushRateLimiter,
    name: String,
    committed: bool,
}

impl RatePermit<'_> {
    /// Finalizes the reserved slot as a completed push timestamp.
    pub fn commit(mut self) {
        let mut records = self.limiter.records.locked();
        let bucket = records.entry(self.name.clone()).or_default();
        bucket.in_flight = bucket.in_flight.saturating_sub(1);
        bucket.sent.push_back(Instant::now());
        self.committed = true;
    }
}

impl Drop for RatePermit<'_> {
    fn drop(&mut self) {
        if !self.committed {
            let mut records = self.limiter.records.locked();
            if let Some(bucket) = records.get_mut(&self.name) {
                bucket.in_flight = bucket.in_flight.saturating_sub(1);
            }
        }
    }
}

/// Rate limit per push name: at most `times` within `window`
pub struct PushRateLimiter {
    records: Mutex<HashMap<String, RateBucket>>,
}

impl Default for PushRateLimiter {
    fn default() -> Self {
        Self::new()
    }
}

impl PushRateLimiter {
    pub fn new() -> Self {
        Self {
            records: Mutex::new(HashMap::new()),
        }
    }

    /// Whether a push is allowed (does not consume quota)
    pub fn check(&self, name: &str, times: usize, window: Duration) -> bool {
        let mut records = self.records.locked();
        let bucket = records.entry(name.to_string()).or_default();
        let now = Instant::now();
        while bucket.sent.front().is_some_and(|t| now.duration_since(*t) > window) {
            bucket.sent.pop_front();
        }
        bucket.sent.len() + bucket.in_flight < times
    }

    /// Atomically reserves a rate-limit slot for an in-flight push, preventing
    /// concurrent callers from bursting past `times` within `window`.
    pub fn try_reserve(&self, name: &str, times: usize, window: Duration) -> Option<RatePermit<'_>> {
        let mut records = self.records.locked();
        let bucket = records.entry(name.to_string()).or_default();
        let now = Instant::now();
        while bucket.sent.front().is_some_and(|t| now.duration_since(*t) > window) {
            bucket.sent.pop_front();
        }
        if bucket.sent.len() + bucket.in_flight >= times {
            return None;
        }
        bucket.in_flight += 1;
        Some(RatePermit {
            limiter: self,
            name: name.to_string(),
            committed: false,
        })
    }

    /// Consume one quota unit after a successful push
    pub fn acquire(&self, name: &str) {
        let mut records = self.records.locked();
        records
            .entry(name.to_string())
            .or_default()
            .sent
            .push_back(Instant::now());
    }
}

mod bark;
mod discord;
mod ntfy;
mod smtp;
mod telegram;

/// Which sender handles `push_type`, or `None` when nothing does.
///
/// Classification only — the string is never rewritten to what this returns,
/// because rewriting `server_chan` to `serverchan` would be this endpoint
/// editing a field the user did not touch.
pub(crate) fn canonical_type(push_type: &str) -> Option<&'static str> {
    match push_type {
        "webhook" => Some("webhook"),
        // `send_notification` routes both spellings to the same sender.
        "serverchan" | "server_chan" => Some("serverchan"),
        "bark" => Some("bark"),
        "ios" => Some("ios"),
        "smtp" => Some("smtp"),
        "telegram" => Some("telegram"),
        "discord" => Some("discord"),
        "ntfy" => Some("ntfy"),
        _ => None,
    }
}

/// Where a channel's credential sits inside its free-form config.
pub(crate) enum Secret {
    /// A key whose value is the credential.
    Key(&'static str),
    /// Every value of a table, the key names staying visible. `headers` is one
    /// table with `Content-Type` and `Authorization` in it, and only one of
    /// those is worth hiding — but hiding the value of each is what keeps the
    /// rule simple enough to be obviously right.
    TableValues(&'static str),
}

pub(crate) fn secrets(push_type: &str) -> &'static [Secret] {
    match canonical_type(push_type) {
        Some("webhook") => &[Secret::TableValues("headers")],
        // Both spellings: `send_serverchan_notification` reads `sc_key` and
        // falls back to `sckey`, so a file may hold either.
        Some("serverchan") => &[Secret::Key("sc_key"), Secret::Key("sckey")],
        Some("bark") => &[Secret::Key("key"), Secret::Key("cipher_key")],
        Some("ios") => &[Secret::Key("token")],
        Some("smtp") => &[Secret::Key("password")],
        Some("telegram") => &[Secret::Key("bot_token")],
        // The URL is the credential: anyone holding it can post.
        Some("discord") => &[Secret::Key("webhook_url")],
        Some("ntfy") => &[Secret::Key("token"), Secret::Key("password")],
        _ => &[],
    }
}

/// [push] with every `${NAME}` in its credentials ([`secrets`]) replaced by
/// the environment variable NAME, so `config.toml` can name a credential
/// kept elsewhere (the service's environment, `.env`). Done at each send,
/// never written back: the file keeps the reference. A variable unset or
/// empty is an error naming it, never a channel sending without its
/// credential.
pub fn resolve(push: &PushConfig) -> std::result::Result<PushConfig, String> {
    resolve_with(push, crate::core::config::env_var)
}

fn resolve_with(push: &PushConfig, env: impl Fn(&str) -> Option<String>) -> std::result::Result<PushConfig, String> {
    let mut out = push.clone();
    let expand = |key: &str, value: &mut TomlValue| -> std::result::Result<(), String> {
        if let TomlValue::String(s) = value {
            *s = expand(s, &env).map_err(|name| format!("'{}': {key} names ${{{name}}}, which is not set", push.name))?;
        }
        Ok(())
    };
    for secret in secrets(&push.push_type) {
        match secret {
            Secret::Key(key) => {
                if let Some(value) = out.config.get_mut(*key) {
                    expand(key, value)?;
                }
            }
            Secret::TableValues(table) => {
                if let Some(TomlValue::Table(values)) = out.config.get_mut(*table) {
                    for (key, value) in values.iter_mut() {
                        expand(&format!("{table}.{key}"), value)?;
                    }
                }
            }
        }
    }
    Ok(out)
}

/// [text] with each `${NAME}` (`NAME`: a letter or `_`, then letters,
/// digits, `_`) replaced from [env], and `$${` written as `${`; anything
/// else, a lone `$` included, stays as written. Errs with the first NAME
/// unset or empty.
fn expand(text: &str, env: impl Fn(&str) -> Option<String>) -> std::result::Result<String, String> {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(at) = rest.find('$') {
        out.push_str(&rest[..at]);
        let after = &rest[at + 1..];
        if let Some(r) = after.strip_prefix("${") {
            out.push_str("${");
            rest = r;
        } else if let Some(r) = after.strip_prefix('{')
            && let Some(end) = r.find('}')
            && is_env_name(&r[..end])
        {
            let name = &r[..end];
            out.push_str(&env(name).filter(|v| !v.is_empty()).ok_or_else(|| name.to_string())?);
            rest = &r[end + 1..];
        } else {
            out.push('$');
            rest = after;
        }
    }
    out.push_str(rest);
    Ok(out)
}

/// Escapes, once, the credentials an agent from before `${NAME}` was read
/// stored (migration 040): meant as typed, in `config.toml` and in [config],
/// which was loaded from it. TODO: remove with `push_literal_pending`.
pub async fn escape_legacy(db: &sqlx::SqlitePool, config: &mut Config) -> anyhow::Result<()> {
    let pending: bool = sqlx::query_scalar("SELECT EXISTS (SELECT 1 FROM push_literal_pending)").fetch_one(db).await?;
    if !pending {
        return Ok(());
    }
    if tokio::fs::try_exists(crate::core::config_file::CONFIG_PATH).await? {
        let mut file = crate::core::config_file::read_async().await?;
        if escape_all(file.push.as_deref_mut().unwrap_or_default()) {
            crate::core::config_file::write_async(&file).await?;
            info!("Escaped `${{` in the push credentials of config.toml: they were meant as typed");
        }
    }
    escape_all(config.push.as_deref_mut().unwrap_or_default());
    sqlx::query("DELETE FROM push_literal_pending").execute(db).await?;
    Ok(())
}

/// Each credential of [pushes] made [literal]; whether one changed.
fn escape_all(pushes: &mut [PushConfig]) -> bool {
    let mut changed = false;
    let mut escape = |value: &mut TomlValue| {
        if let TomlValue::String(s) = value
            && s.contains("${")
        {
            *s = literal(s);
            changed = true;
        }
    };
    for push in pushes {
        for secret in secrets(&push.push_type) {
            match secret {
                Secret::Key(key) => {
                    if let Some(value) = push.config.get_mut(*key) {
                        escape(value);
                    }
                }
                Secret::TableValues(table) => {
                    if let Some(TomlValue::Table(values)) = push.config.get_mut(*table) {
                        values.iter_mut().for_each(|(_, value)| escape(value));
                    }
                }
            }
        }
    }
    changed
}

/// [text] as [expand] gives it back unchanged: each `${` escaped.
pub(crate) fn literal(text: &str) -> String {
    text.replace("${", "$${")
}

fn is_env_name(name: &str) -> bool {
    let mut chars = name.chars();
    chars.next().is_some_and(|c| c.is_ascii_alphabetic() || c == '_') && chars.all(|c| c.is_ascii_alphanumeric() || c == '_')
}

/// What a push says, and what the account's devices sort it by.
#[derive(Debug, Clone, Copy)]
pub struct Alert<'a> {
    pub message: &'a str,
    pub level: Level,
    /// What a newer alert replaces on a device (`rule:cpu-high`,
    /// `storage:md0`).
    pub thread: &'a str,
}

/// Per-`AppState` push delivery state (rate limiters, in-flight serialization,
/// backoff, and round-robin history), isolated per server instance.
#[derive(Default)]
pub struct PushState {
    channels: Mutex<HashMap<(usize, String), Arc<Record>>>,
    lkc: Arc<Record>,
}

/// An [`Alert`] put aside until its outlet takes it.
#[derive(Debug, Clone)]
struct Waiting {
    message: String,
    level: Level,
    thread: String,
    /// How often sending it has failed.
    failed: u32,
}

/// How many alerts wait for one outlet; past it the oldest is given up.
const MAX_WAITING: usize = 32;
/// How often one is tried. A channel that refuses it would hold up the others.
const MAX_TRIES: u32 = 5;
/// How long between two looks at whether an outlet has room.
const LOOK_AGAIN: Duration = Duration::from_secs(1);

/// Where an alert goes.
#[derive(Clone)]
enum Outlet {
    /// With its place among the configured ones: `config.toml` may name two
    /// alike.
    Channel(usize, PushConfig),
    /// The LK Cloud account's devices (`lkc::push`).
    Lkc,
}

/// How a send ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Sent {
    Yes,
    /// Nothing was sent: the rate limit has no room.
    Limited,
    /// Outlet is currently inactive (e.g. LK Cloud signed out); not a failure.
    Skipped,
    Failed,
}

impl Outlet {
    /// Every configured channel, and the account's devices.
    fn all(config: &Config) -> Vec<Self> {
        let mut all: Vec<Self> = config.get_push().into_iter().enumerate().map(|(place, push)| Self::Channel(place, push)).collect();
        // TODO: `Config::lkc` goes once LK Cloud ships.
        if config.lkc {
            all.push(Self::Lkc);
        }
        all
    }

    fn name(&self) -> &str {
        match self {
            Self::Channel(_, push) => &push.name,
            Self::Lkc => "lkc",
        }
    }

    /// Kept apart for the account: a channel the operator named `lkc` does not
    /// share its budget.
    fn record(&self, push_state: &PushState) -> Arc<Record> {
        match self {
            Self::Channel(place, push) => push_state
                .channels
                .locked()
                .entry((*place, push.name.clone()))
                .or_default()
                .clone(),
            Self::Lkc => push_state.lkc.clone(),
        }
    }

    /// Sends [alert] within the rate limit (`config.get_push_rate()`).
    async fn send(&self, state: &AppState, record: &Record, alert: Alert<'_>) -> Sent {
        let (times, window) = state.config.get_push_rate();
        let Some(permit) = record.rate.try_reserve(self.name(), times, window) else {
            return Sent::Limited;
        };
        let outcome = match self {
            Self::Channel(_, push) => match send_notification(&state.config, push, alert.message).await {
                Ok(()) => Sent::Yes,
                Err(e) => {
                    warn!("Failed to send push notification via '{}': {}", push.name, e);
                    record.failed(Instant::now());
                    Sent::Failed
                }
            },
            Self::Lkc => match crate::lkc::push(state, alert).await {
                crate::lkc::PushOutcome::Sent => Sent::Yes,
                crate::lkc::PushOutcome::Skipped => Sent::Skipped,
                crate::lkc::PushOutcome::Failed => {
                    record.failed(Instant::now());
                    Sent::Failed
                }
            },
        };
        if outcome == Sent::Yes {
            permit.commit();
            record.answered();
        }
        outcome
    }
}

/// How long a channel that failed is left alone by the rules, doubled with each
/// failure in a row.
const FIRST_RETRY: Duration = Duration::from_secs(15);
const LONGEST_RETRY: Duration = Duration::from_secs(300);

type RuleKey = (String, String, String, String);

/// What is kept of an outlet between sends.
#[derive(Default)]
struct Record {
    rate: PushRateLimiter,
    /// Held while one check's alerts are sent, so that an outlet that does not
    /// answer has one request waiting.
    round: Arc<AsyncMutex<()>>,
    past: Mutex<Past>,
    /// Alerts said once, in the order they came.
    later: Mutex<VecDeque<Waiting>>,
    /// One was put in [`Self::later`].
    added: Notify,
}

#[derive(Default)]
struct Past {
    /// When each rule was last sent, or failed to be. As many as are configured,
    /// which takes a restart to change.
    tried: HashMap<RuleKey, Instant>,
    failures: u32,
    retry_at: Option<Instant>,
}

impl Record {
    fn failed(&self, now: Instant) {
        let mut past = self.past.locked();
        let wait = FIRST_RETRY.saturating_mul(1 << past.failures.min(8)).min(LONGEST_RETRY);
        past.failures = past.failures.saturating_add(1);
        past.retry_at = Some(now + wait);
    }

    fn answered(&self) {
        let mut past = self.past.locked();
        past.failures = 0;
        past.retry_at = None;
    }

    /// Puts [alert] aside, for one before it about the same thing, which it
    /// replaces on a device as well.
    fn put_aside(&self, outlet: &str, alert: Waiting) {
        let mut later = self.later.locked();
        later.retain(|w| w.thread != alert.thread);
        if later.len() >= MAX_WAITING
            && let Some(dropped) = later.pop_front()
        {
            warn!("Push '{outlet}' has too many alerts waiting; giving up on {}", dropped.thread);
        }
        later.push_back(alert);
        self.added.notify_one();
    }

    /// Whether an alert waits for room, which is then not the rules' to take:
    /// they are raised again at the next check. One that failed waits for the
    /// outlet, and holds nobody up.
    fn is_wanted(&self) -> bool {
        self.later.locked().front().is_some_and(|w| w.failed == 0)
    }

    fn waits(&self, now: Instant) -> bool {
        self.past.locked().retry_at.is_some_and(|at| now < at)
    }

    fn wait_duration(&self, now: Instant) -> Option<Duration> {
        self.past.locked().retry_at.and_then(|at| at.checked_duration_since(now)).filter(|d| !d.is_zero())
    }

    /// [firing] with the rules tried longest ago first: the rate limit may have
    /// room for one, and would otherwise always give it to the first configured.
    /// A failure counts: a message the channel refuses would hold up the others.
    fn in_turn<'a>(&self, firing: &'a [Firing]) -> Vec<&'a Firing> {
        let past = self.past.locked();
        let mut turn: Vec<&Firing> = firing.iter().collect();
        turn.sort_by_cached_key(|fired| past.tried.get(&rule_key(fired)).copied());
        turn
    }

    fn tried(&self, fired: &Firing, now: Instant) {
        self.past.locked().tried.insert(rule_key(fired), now);
    }
}

fn rule_key(fired: &Firing) -> RuleKey {
    let (rule, monitor_type, matcher, threshold) = fired.key();
    (
        rule.to_owned(),
        monitor_type.to_owned(),
        matcher.to_owned(),
        threshold.to_owned(),
    )
}

/// Has [alert], which is raised once, sent through every configured channel,
/// each within its rate limit, and to the LK Cloud account's devices when this
/// agent is signed in. [`send_waiting`] does it: whoever raises one does not
/// wait for a channel that does not answer.
pub fn push_all(state: &AppState, alert: Alert<'_>) {
    let Alert { message, level, thread } = alert;
    for outlet in Outlet::all(&state.config) {
        let alert = Waiting { message: message.into(), level, thread: thread.into(), failed: 0 };
        outlet.record(&state.push_state).put_aside(outlet.name(), alert);
    }
}

/// Sends what [`push_all`] was given, each outlet's as soon as it takes it,
/// until the agent stops.
pub async fn send_waiting(state: Arc<AppState>) {
    let outlets = Outlet::all(&state.config).into_iter().map(|outlet| {
        let state = &state;
        async move {
            let record = outlet.record(&state.push_state);
            loop {
                if let Some(delay) = send_next(state, &outlet, &record).await {
                    tokio::select! {
                        _ = tokio::time::sleep(delay) => {}
                        _ = record.added.notified() => {}
                    }
                } else {
                    record.added.notified().await;
                }
            }
        }
    });
    join_all(outlets).await;
}

/// Offers [outlet] the first alert waiting for it. Returns how long to wait
/// before trying again when alerts remain, or `None` when the queue is empty.
async fn send_next(state: &AppState, outlet: &Outlet, record: &Record) -> Option<Duration> {
    let _round = record.round.lock().await;
    let next = record.later.locked().front().cloned()?;
    if let Some(delay) = record.wait_duration(Instant::now()) {
        return Some(delay);
    }
    let sent = outlet.send(state, record, Alert { message: &next.message, level: next.level, thread: &next.thread }).await;
    let mut later = record.later.locked();
    // Replaced by a newer one meanwhile: that one is still to be sent.
    let first = later.front_mut().filter(|w| w.thread == next.thread && w.message == next.message);
    match (sent, first) {
        (Sent::Limited, _) | (_, None) => {}
        (Sent::Failed, Some(w)) if w.failed + 1 < MAX_TRIES => w.failed += 1,
        (sent, Some(w)) => {
            if sent == Sent::Failed {
                warn!("Push '{}' failed {MAX_TRIES} times; giving up on {}", outlet.name(), w.thread);
            }
            later.pop_front();
        }
    }
    if later.is_empty() {
        return None;
    }
    drop(later);
    Some(record.wait_duration(Instant::now()).unwrap_or(LOOK_AGAIN))
}

/// Sends the alerts of the rules [firing] at one check like [`push_all`],
/// without the caller waiting for a channel. A rule that lasts is raised again
/// at the next check, so an outlet still busy with an earlier one, or left
/// alone after a failure, passes over this one.
pub fn push_firing(state: &Arc<AppState>, firing: &[Firing]) {
    if firing.is_empty() {
        return;
    }
    let firing: Arc<[Firing]> = firing.into();
    for outlet in Outlet::all(&state.config) {
        let record = outlet.record(&state.push_state);
        let Ok(round) = record.round.clone().try_lock_owned() else { continue };
        if record.waits(Instant::now()) || record.is_wanted() {
            continue;
        }
        let (state, firing) = (state.clone(), firing.clone());
        tokio::spawn(async move {
            let _round = round;
            for fired in record.in_turn(&firing) {
                let thread = format!("rule:{}", fired.rule);
                let alert = Alert { message: &fired.message, level: Level::Warning, thread: &thread };
                match outlet.send(&state, &record, alert).await {
                    Sent::Yes => record.tried(fired, Instant::now()),
                    Sent::Limited => {
                        debug!("Push '{}' rate limit reached", outlet.name());
                        break;
                    }
                    Sent::Skipped => break,
                    Sent::Failed => {
                        record.tried(fired, Instant::now());
                        break;
                    }
                }
            }
        });
    }
}

pub async fn send_notification(config: &Config, push: &PushConfig, message: &str) -> Result<()> {
    let _permit = push_limit()
        .clone()
        .acquire_owned()
        .await
        .map_err(|_| crate::utils::error::MonitorError::Push("Push queue is unavailable".to_string()))?;
    let push = &resolve(push).map_err(push_error)?;
    tokio::time::timeout(SEND_TIMEOUT, send_through(config, push, message))
        .await
        .map_err(|_| push_error(format!("no answer within {} s", SEND_TIMEOUT.as_secs())))?
}

async fn send_through(config: &Config, push: &PushConfig, message: &str) -> Result<()> {
    match push.push_type.as_str() {
        "webhook" => send_webhook_notification(config, push, message).await,
        "serverchan" => send_serverchan_notification(config, push, message).await,
        "server_chan" => send_serverchan_notification(config, push, message).await, // Go compatibility
        "bark" => bark::send(config, push, message).await,
        "ios" => send_ios_notification(config, push, message).await,
        "smtp" => smtp::send(config, push, message).await,
        "telegram" => telegram::send(config, push, message).await,
        "discord" => discord::send(config, push, message).await,
        "ntfy" => ntfy::send(config, push, message).await,
        _ => {
            warn!("Unknown push type: {}", push.push_type);
            Ok(())
        }
    }
}

/// Checks what a channel's sender would refuse at send time, so a save can
/// report it instead of a rule failing silently later. The required keys and
/// the credential rules are `api::push`'s; this is what only the sender knows:
/// a URL that is not http(s), an address that does not parse, a key of the
/// wrong length, a password that would cross the network in clear.
pub fn validate(push: &PushConfig) -> std::result::Result<(), String> {
    let push = &resolve(push)?;
    let urls: &[&str] = match push.push_type.as_str() {
        "webhook" => &["url"],
        "bark" => &["server"],
        "telegram" => &["api_base"],
        "discord" => &["webhook_url"],
        "ntfy" => &["server"],
        _ => &[],
    };
    for key in urls {
        if let Some(url) = text(push, key)
            && !(url.starts_with("http://") || url.starts_with("https://"))
        {
            return Err(format!("'{}' has a {key} that is not http(s)", push.name));
        }
    }
    let checked = match push.push_type.as_str() {
        "serverchan" | "server_chan" => validate_serverchan(push),
        "bark" => bark::validate(push),
        "smtp" => smtp::validate(push),
        "telegram" => telegram::validate(push),
        "discord" => discord::validate(push),
        "ntfy" => ntfy::validate(push),
        _ => Ok(()),
    };
    checked.map_err(|error| format!("'{}': {error}", push.name))
}

fn push_error(message: impl Into<String>) -> crate::utils::error::MonitorError {
    crate::utils::error::MonitorError::Push(message.into())
}

/// A string setting with something in it. A blank one is how a cleared field
/// arrives, and every sender treats it as absent so its default applies.
fn text<'a>(push: &'a PushConfig, key: &str) -> Option<&'a str> {
    push.config
        .get(key)
        .and_then(|value| value.as_str())
        .filter(|value| !value.trim().is_empty())
}

fn flag(push: &PushConfig, key: &str) -> Option<bool> {
    push.config.get(key).and_then(|value| value.as_bool())
}

fn integer(push: &PushConfig, key: &str) -> Option<i64> {
    push.config.get(key).and_then(|value| value.as_integer())
}

/// A list setting given either as a TOML array or as one comma-separated
/// string, the form a text field in the editors produces.
fn list(push: &PushConfig, key: &str) -> Vec<String> {
    match push.config.get(key) {
        Some(TomlValue::String(value)) => value
            .split(',')
            .map(str::trim)
            .filter(|item| !item.is_empty())
            .map(str::to_string)
            .collect(),
        Some(TomlValue::Array(values)) => values
            .iter()
            .filter_map(|value| value.as_str())
            .map(str::trim)
            .filter(|item| !item.is_empty())
            .map(str::to_string)
            .collect(),
        _ => Vec::new(),
    }
}

/// Sends [request], which is an error where the server names another address: a
/// client that follows that asks there without the message, and takes the page
/// it gets for a success, or hands the message and its credentials to whoever
/// was named. What is all in its address (a `GET`) is asked for there instead.
/// So is the answer of a webhook ([answers_elsewhere]) that took the message and
/// has it at another address (`303`, or `302` as every client reads it).
async fn send_request(request: RequestBuilder, answers_elsewhere: bool) -> Result<Response> {
    let (client, request) = request.build_split();
    let request = request?;
    let mut follow = request.method() == Method::GET;
    let mut headers = request.headers().clone();
    headers.remove(CONTENT_TYPE);
    headers.remove(CONTENT_LENGTH);
    headers.remove(TRANSFER_ENCODING);
    let mut response = client.execute(request).await?;
    for _ in 0..MAX_REDIRECTS {
        let from = response.url();
        let location = response.headers().get(LOCATION).filter(|_| response.status().is_redirection());
        let Some(to) = location.and_then(|to| from.join(to.to_str().ok()?).ok()) else {
            return Ok(response);
        };
        let same_host = to.host_str() == from.host_str();
        let same_origin = same_host
            && to.scheme() == from.scheme()
            && to.port_or_known_default() == from.port_or_known_default();
        let same_path = to.path().trim_end_matches('/') == from.path().trim_end_matches('/');
        let taken = matches!(response.status(), StatusCode::FOUND | StatusCode::SEE_OTHER)
            && !(same_host && same_path);
        if !follow && !(answers_elsewhere && taken) {
            return Err(push_error(format!("not sent: the server is at {} now", to.origin().ascii_serialization())));
        }
        follow = true;
        // Once redirected cross-origin (host, port, or scheme change), drop
        // original headers permanently so subsequent hops never receive them.
        if !same_origin {
            headers.clear();
        }
        let mut next = http_client().get(&to);
        if !headers.is_empty() {
            next = next.headers(headers.clone());
        }
        response = next.send().await?;
    }
    if response.status().is_redirection() && response.headers().contains_key(LOCATION) {
        return Err(push_error(format!("too many redirects (>{MAX_REDIRECTS})")));
    }
    Ok(response)
}

/// Sends a request and reads at most [`MAX_RESPONSE_BYTES`] of the answer,
/// checked against the channel's expected status and `body_regex`.
async fn deliver(push: &PushConfig, request: RequestBuilder) -> Result<String> {
    let response = send_request(request, false).await?;
    let status = response.status();
    let body = response_text_limited(response).await?;
    validate_response(push, status.as_u16(), &body)?;
    Ok(body)
}

async fn send_webhook_notification(config: &Config, push: &PushConfig, message: &str) -> Result<()> {
    let client = http_client();
    
    // Extract webhook configuration
    let url = push.config.get("url")
        .and_then(|v| v.as_str())
        .ok_or_else(|| crate::utils::error::MonitorError::Push("Missing webhook URL".to_string()))?;
    
    let method = push.config.get("method")
        .and_then(|v| v.as_str())
        .unwrap_or("POST");
    
    let headers = push.config.get("headers")
        .and_then(|v| v.as_table())
        .cloned()
        .unwrap_or_default();
    
    // Build request body from template
    let body_template = push.config.get("body_template")
        .or_else(|| push.config.get("body"))
        .and_then(|v| v.as_table())
        .cloned();
    
    let mut body_value = body_template
        .map(|template| Value::Object(template.into_iter().map(|(key, value)| (key, toml_value_to_json(&value))).collect()))
        .or_else(|| push.config.get("body").map(toml_value_to_json))
        .unwrap_or_else(|| Value::Object(serde_json::Map::new()));
    replace_template_variables(&mut body_value, message, &config.get_server_name());
    
    // Build request
    let mut request = match method.to_uppercase().as_str() {
        "GET" => client.get(url),
        "POST" => client.post(url),
        "PUT" => client.put(url),
        "PATCH" => client.patch(url),
        _ => client.post(url),
    };
    
    // Add headers
    for (key, toml_val) in headers.iter() {
        if let Some(value_str) = toml_val.as_str() {
            request = request.header(key, value_str);
        }
    }
    
    // Add body for non-GET requests
    if method.to_uppercase() != "GET" {
        request = request.json(&body_value);
    }
    
    let response = send_request(request, true).await?;
    let status = response.status();
    let response_text = response_text_limited(response).await?;
    
    validate_response(push, status.as_u16(), &response_text)?;
    info!("Webhook notification sent successfully to {}", push.name);
    
    Ok(())
}

fn validate_serverchan(push: &PushConfig) -> std::result::Result<(), String> {
    if let Some(sc_key) = text(push, "sc_key").or_else(|| text(push, "sckey")) {
        serverchan_endpoint(sc_key)?;
    }
    Ok(())
}

/// Resolves a ServerChan SendKey to its API endpoint URL:
/// - `scx-<uid>-<secret>` (ServerChan Max, strictly case-sensitive):
///   `https://<uid>.max.ft07.com/<sendkey>.send`
/// - `sctp<uid>t<secret>` (ServerChan3):
///   `https://<uid>.push.ft07.com/send/<sendkey>.send`
/// - Otherwise (ServerChan Turbo `SCT...` etc.):
///   `https://sctapi.ftqq.com/<sendkey>.send`
///
/// Invalid `scx-` or `sctp` keys return an explicit error rather than
/// falling back to `sctapi.ftqq.com`, and never include the raw key.
fn serverchan_endpoint(sc_key: &str) -> std::result::Result<String, String> {
    let key = sc_key.trim();
    if key.is_empty() {
        return Err("Missing ServerChan SCKey".to_string());
    }
    if key.starts_with("scx-") {
        static MAX_RE: OnceLock<regex::Regex> = OnceLock::new();
        let re = MAX_RE.get_or_init(|| {
            regex::Regex::new(r"^scx-([1-9][0-9]{0,19})-(.+)$").expect("valid ServerChan Max regex")
        });
        let captures = re.captures(key).ok_or_else(|| {
            "Invalid ServerChan Max sendkey format (expected scx-<uid>-<secret>)".to_string()
        })?;
        return Ok(serverchan_url(&format!("https://{}.max.ft07.com", &captures[1]), &[], key));
    }
    if key.starts_with("sctp") {
        static SC3_RE: OnceLock<regex::Regex> = OnceLock::new();
        let re = SC3_RE.get_or_init(|| {
            regex::Regex::new(r"^sctp([0-9]+)t(.+)$").expect("valid ServerChan3 regex")
        });
        let captures = re.captures(key).ok_or_else(|| {
            "Invalid ServerChan3 sendkey format (expected sctp<uid>t<secret>)".to_string()
        })?;
        return Ok(serverchan_url(&format!("https://{}.push.ft07.com", &captures[1]), &["send"], key));
    }
    Ok(serverchan_url("https://sctapi.ftqq.com", &[], key))
}

/// The key is one path segment, escaped: a `/`, `?` or `#` in it never
/// reaches another path or the query.
fn serverchan_url(origin: &str, dirs: &[&str], key: &str) -> String {
    let mut url = url::Url::parse(origin).expect("valid ServerChan origin");
    url.path_segments_mut()
        .expect("http URL has a path")
        .clear()
        .extend(dirs)
        .push(&format!("{key}.send"));
    url.into()
}

async fn send_serverchan_notification(config: &Config, push: &PushConfig, message: &str) -> Result<()> {
    // Extract ServerChan configuration
    // A blank key is none: nothing is sent to ServerChan without one.
    let sc_key = text(push, "sc_key")
        .or_else(|| text(push, "sckey"))
        .ok_or_else(|| crate::utils::error::MonitorError::Push("Missing ServerChan SCKey".to_string()))?;
    let url = serverchan_endpoint(sc_key).map_err(push_error)?;
    send_serverchan_to_url(config, push, message, &url).await
}

async fn send_serverchan_to_url(config: &Config, push: &PushConfig, message: &str, url: &str) -> Result<()> {
    let client = http_client();
    
    let title = push.config.get("title")
        .and_then(|v| v.as_str())
        .unwrap_or("ServerBox Monitor");
    let desp = push.config.get("desp")
        .and_then(|v| v.as_str())
        .unwrap_or(message);
    
    let title = replace_template_string(title, message, &config.get_server_name());
    let desp = replace_template_string(desp, message, &config.get_server_name());
    let legacy = is_legacy_go_push(push);
    let request = if legacy {
        let url = format!(
            "{url}?title={}&desp={}",
            go_url_encode(&title),
            go_url_encode(&desp),
        );
        client.get(&url)
    } else {
        client.post(url).json(&serde_json::json!({ "title": title, "desp": desp }))
    };
    let response_text = deliver(push, request).await?;
    
    // The Go endpoint contract was configured status/regex only. The current
    // ServerChan implementation additionally understands its JSON `{code:0}`
    // response; applying that new requirement to old configs would turn a
    // successful legacy response into a false failure.
    if legacy {
        return Ok(());
    }

    // Validate response
    if let Ok(parsed) = serde_json::from_str::<Value>(&response_text) {
        if let Some(code) = parsed.get("code").and_then(|c| c.as_i64()) {
            if code == 0 {
        info!("ServerChan notification sent successfully to {}", push.name);
            } else {
                return Err(crate::utils::error::MonitorError::Push(format!(
                    "ServerChan notification failed: {code} - {response_text}"
                )));
            }
        } else {
            return Err(crate::utils::error::MonitorError::Push(format!(
                "ServerChan response missing code field: {response_text}"
            )));
        }
    } else {
        return Err(crate::utils::error::MonitorError::Push(format!(
            "Failed to parse ServerChan response: {response_text}"
        )));
    }
    
    Ok(())
}

async fn send_ios_notification(config: &Config, push: &PushConfig, message: &str) -> Result<()> {
    let client = http_client();
    
    // Extract iOS configuration
    let token = text(push, "token")
        .ok_or_else(|| crate::utils::error::MonitorError::Push("Missing iOS token".to_string()))?;
    
    let title = push.config.get("title")
        .and_then(|v| v.as_str())
        .unwrap_or("ServerBox Monitor");
    let content = push.config.get("content")
        .and_then(|v| v.as_str())
        .unwrap_or(message);
    
    // Build request body
    let body = serde_json::json!({
        "token": token,
        "title": replace_template_string(title, message, &config.get_server_name()),
        "content": replace_template_string(content, message, &config.get_server_name())
    });
    
    let request = client.post("https://push.lolli.tech/v1/ios")
        .json(&body)
        .header("AppID", "com.lollipopkit.toolbox")
        .header("Content-Type", "application/json")
        .header("Env", "prod");
    let response = send_request(request, false).await?;
    
    let status_code = response.status();
    let response_text = response_text_limited(response).await?;

    if !status_code.is_success() {
        warn!("iOS notification failed: {} - {}", status_code, response_text);
        return Err(crate::utils::error::MonitorError::Push(format!(
            "Unexpected status code: {}",
            status_code
        )));
    }
    
    // Check if there's an expected response code
    if let Some(expected_code) = push.config.get("code").and_then(|v| v.as_integer())
        && status_code.as_u16() != expected_code as u16
    {
        warn!("iOS notification failed: {} - {}", status_code, response_text);
        return Err(crate::utils::error::MonitorError::Push(format!("Unexpected status code: {}", status_code)));
    }
    
    // Check if there's a specific expected response pattern
    if let Some(body_regex) = push.config.get("body_regex").and_then(|v| v.as_str()) {
        let re = regex::Regex::new(body_regex)
            .map_err(|e| crate::utils::error::MonitorError::Push(format!("Invalid regex pattern: {}", e)))?;
        
        if !re.is_match(&response_text) {
            warn!("iOS notification response didn't match expected pattern: {}", response_text);
            return Err(crate::utils::error::MonitorError::Push(format!("Response validation failed: {}", response_text)));
        }
    }
    
    info!("iOS notification sent successfully to {}", push.name);
    Ok(())
}

fn toml_value_to_json(toml_val: &TomlValue) -> Value {
    match toml_val {
        TomlValue::String(s) => Value::String(s.clone()),
        TomlValue::Integer(i) => Value::Number(serde_json::Number::from(*i)),
        TomlValue::Float(f) => Value::Number(serde_json::Number::from_f64(*f).unwrap_or(serde_json::Number::from(0))),
        TomlValue::Boolean(b) => Value::Bool(*b),
        TomlValue::Array(arr) => Value::Array(arr.iter().map(toml_value_to_json).collect()),
        TomlValue::Table(table) => {
            let mut map = serde_json::Map::new();
            for (key, val) in table.iter() {
                map.insert(key.clone(), toml_value_to_json(val));
            }
            Value::Object(map)
        }
        TomlValue::Datetime(dt) => Value::String(dt.to_string()),
    }
}

fn replace_template_variables(value: &mut Value, message: &str, server_name: &str) {
    match value {
        Value::String(s) => {
            *s = replace_template_string(s, message, server_name);
        }
        Value::Object(obj) => {
            for (_, v) in obj.iter_mut() {
                replace_template_variables(v, message, server_name);
            }
        }
        Value::Array(arr) => {
            for v in arr.iter_mut() {
                replace_template_variables(v, message, server_name);
            }
        }
        _ => {}
    }
}

fn replace_template_string(template: &str, message: &str, server_name: &str) -> String {
    render(template, message, server_name, |value| value.to_string())
}

/// Fills `{{message}}` (or `{{msg}}`) and `{{name}}` in one pass, passing each
/// value through `escape` — for a channel whose text is markup, the values are
/// plain text and must not be read as any. One pass also means a message that
/// happens to contain `{{name}}` stays as written.
fn render(template: &str, message: &str, server_name: &str, escape: impl Fn(&str) -> String) -> String {
    let mut out = String::with_capacity(template.len() + message.len());
    let mut rest = template;
    while let Some(start) = rest.find("{{") {
        out.push_str(&rest[..start]);
        let after = &rest[start..];
        let value = [("{{message}}", message), ("{{msg}}", message), ("{{name}}", server_name)]
            .into_iter()
            .find(|(placeholder, _)| after.starts_with(placeholder));
        match value {
            Some((placeholder, value)) => {
                out.push_str(&escape(value));
                rest = &after[placeholder.len()..];
            }
            None => {
                out.push_str("{{");
                rest = &after[2..];
            }
        }
    }
    out.push_str(rest);
    out
}

fn validate_response(push: &PushConfig, status: u16, body: &str) -> Result<()> {
    if let Some(expected) = push.config.get("expected_http_status").and_then(|v| v.as_integer()) {
        if status != expected as u16 {
            return Err(crate::utils::error::MonitorError::Push(format!(
                "{} returned {status}, expected {expected}",
                push.name
            )));
        }
    } else if !(200..300).contains(&status) {
        return Err(crate::utils::error::MonitorError::Push(format!(
            "{} returned HTTP {status}: {body}",
            push.name
        )));
    }
    if let Some(pattern) = push.config.get("body_regex").and_then(|v| v.as_str()) {
        let regex = regex::Regex::new(pattern)
            .map_err(|error| crate::utils::error::MonitorError::Push(format!("Invalid regex pattern: {error}")))?;
        if !regex.is_match(body) {
            return Err(crate::utils::error::MonitorError::Push(format!(
                "{} response did not match body_regex",
                push.name
            )));
        }
    }
    Ok(())
}

fn is_legacy_go_push(push: &PushConfig) -> bool {
    push.config
        .get("legacy_go_format")
        .and_then(|value| value.as_bool())
        .unwrap_or(false)
}

fn url_encode(input: &str) -> String {
    use percent_encoding::{utf8_percent_encode, NON_ALPHANUMERIC};
    utf8_percent_encode(input, NON_ALPHANUMERIC).to_string()
}

/// Go's `url.QueryEscape`, which the old Bark path used, spells spaces as
/// `+`. The newer Bark form uses RFC percent encoding in a query parameter.
fn go_url_encode(input: &str) -> String {
    url_encode(input).replace("%20", "+")
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    #[test]
    fn a_reference_is_replaced_and_the_rest_left_as_written() {
        let env = |name: &str| match name {
            "TOKEN" => Some("t0k".to_string()),
            "EMPTY" => Some(String::new()),
            _ => None,
        };
        assert_eq!(expand("${TOKEN}", env).as_deref(), Ok("t0k"));
        assert_eq!(expand("Bearer ${TOKEN}!", env).as_deref(), Ok("Bearer t0k!"));
        for literal in ["p$ss", "${", "${1A}", "${a-b}", "${TOKEN", "$TOKEN", "${}"] {
            assert_eq!(expand(literal, env).as_deref(), Ok(literal));
        }
        assert_eq!(expand("$${TOKEN}", env).as_deref(), Ok("${TOKEN}"), "escaped");
        for text in ["a${TOKEN}b", "a$${b", "$", "$$", "${", "$$${X}", "x$"] {
            assert_eq!(expand(&literal(text), |_| None).as_deref(), Ok(text), "{text}");
        }
        assert_eq!(expand("${UNSET}", env), Err("UNSET".to_string()));
        assert_eq!(expand("${EMPTY}", env), Err("EMPTY".to_string()), "empty is unset");
    }

    #[test]
    fn an_older_agents_credentials_stay_as_typed() {
        let config: toml::Table = toml::toml! {
            key = "a${HOME}b"
            title = "${HOME}"
        };
        let mut pushes = vec![PushConfig { name: "b".into(), push_type: "bark".into(), config }];
        assert!(escape_all(&mut pushes));
        assert_eq!(pushes[0].config["key"].as_str(), Some("a$${HOME}b"));
        assert_eq!(pushes[0].config["title"].as_str(), Some("${HOME}"), "not a credential");
        assert_eq!(resolve_with(&pushes[0], |_| Some("x".into())).unwrap().config["key"].as_str(), Some("a${HOME}b"));
        assert!(!escape_all(&mut [PushConfig { name: "c".into(), push_type: "bark".into(), config: toml::toml! { key = "plain" } }]));
    }

    fn fired(rule: &str, threshold: &str) -> Firing {
        Firing {
            rule: rule.into(),
            monitor_type: "cpu".into(),
            matcher: "cpu".into(),
            threshold: threshold.into(),
            value: "95.00%".into(),
            message: format!("{rule} {threshold}"),
        }
    }

    #[test]
    fn every_rule_gets_its_turn() {
        let record = Record::default();
        // Named alike: a rule is all of it.
        let firing = [fired("", ">=80%"), fired("", ">=90%"), fired("disk", ">=90%")];
        let start = Instant::now();
        let mut tried = Vec::new();
        for i in 0..4 {
            // A rate of one: the first in turn is sent, the rest are not.
            let first = record.in_turn(&firing)[0];
            record.tried(first, start + Duration::from_secs(i));
            tried.push(first.message.clone());
        }
        assert_eq!(tried, [" >=80%", " >=90%", "disk >=90%", " >=80%"]);
    }

    #[test]
    fn what_waits_is_bounded_and_one_a_thread() {
        let record = Record::default();
        let waiting = |thread: String, failed| Waiting { message: "m".into(), level: Level::Warning, thread, failed };
        for i in 0..MAX_WAITING + 3 {
            record.put_aside("ch", waiting(format!("t{i}"), 0));
        }
        record.put_aside("ch", waiting("t9".into(), 0));
        let threads: Vec<String> = record.later.locked().iter().map(|w| w.thread.clone()).collect();
        assert_eq!(threads.len(), MAX_WAITING);
        assert_eq!((threads[0].as_str(), threads.last().unwrap().as_str()), ("t3", "t9"));
        assert!(record.is_wanted());
        // One that failed waits for the outlet, and the rules do not for it.
        let failed = Record::default();
        failed.put_aside("ch", waiting("t".into(), 1));
        assert!(!failed.is_wanted());
    }

    #[test]
    fn channels_named_alike_are_kept_apart() {
        let push_state = PushState::default();
        let push = PushConfig { name: "same".into(), push_type: "webhook".into(), config: toml::Table::new() };
        let at = |place| Outlet::Channel(place, push.clone()).record(&push_state);
        assert!(Arc::ptr_eq(&at(0), &at(0)));
        assert!(!Arc::ptr_eq(&at(0), &at(1)));
    }

    #[test]
    fn an_outlet_that_fails_is_left_alone_longer_each_time() {
        let record = Record::default();
        let now = Instant::now();
        assert!(!record.waits(now));
        record.failed(now);
        assert!(record.waits(now + FIRST_RETRY - Duration::from_secs(1)));
        assert!(!record.waits(now + FIRST_RETRY));
        record.failed(now);
        assert!(record.waits(now + FIRST_RETRY));
        for _ in 0..40 {
            record.failed(now);
        }
        assert!(!record.waits(now + LONGEST_RETRY), "never longer than that");
        record.answered();
        assert!(!record.waits(now));
    }

    #[test]
    fn only_credentials_are_resolved() {
        let config: toml::Table = toml::toml! {
            url = "https://h/${TOKEN}"
            body_template = "${TOKEN}"
            [headers]
            Authorization = "Bearer ${TOKEN}"
        };
        let push = PushConfig { name: "w".into(), push_type: "webhook".into(), config };
        let env = |name: &str| (name == "TOKEN").then(|| "t0k".to_string());
        let resolved = resolve_with(&push, env).unwrap();
        assert_eq!(resolved.config["headers"]["Authorization"].as_str(), Some("Bearer t0k"));
        assert_eq!(resolved.config["url"].as_str(), Some("https://h/${TOKEN}"), "not a credential");
        assert_eq!(resolved.config["body_template"].as_str(), Some("${TOKEN}"));
        let err = resolve_with(&push, |_| None).unwrap_err();
        assert!(err.contains("headers.Authorization") && err.contains("${TOKEN}"), "{err}");
    }

    #[tokio::test]
    async fn a_blank_key_sends_nothing() {
        // Each refused before a request: ServerChan's and the push server's
        // addresses are third parties', and the message would go in it.
        for (push_type, key) in [("serverchan", "sc_key"), ("ios", "token")] {
            let mut config = toml::Table::new();
            config.insert(key.into(), TomlValue::String("  ".into()));
            let push = PushConfig { name: push_type.into(), push_type: push_type.into(), config };
            let err = send_notification(&Config::default(), &push, "secret alert").await.unwrap_err();
            assert!(err.to_string().contains("Missing"), "{push_type}: {err}");
        }
    }

    async fn local_response(status: u16, body: Vec<u8>) -> String {
        let (url, _) = local_server(status, body).await;
        url
    }

    pub(super) async fn local_server(status: u16, body: Vec<u8>) -> (String, tokio::task::JoinHandle<Vec<u8>>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        (url, tokio::spawn(async move { answer(&listener, status, "", &body).await }))
    }

    /// Answers one request with [status], the header lines [extra] and [body].
    /// The request as it came.
    async fn answer(listener: &TcpListener, status: u16, extra: &str, body: &[u8]) -> Vec<u8> {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        let mut buffer = [0_u8; 1024];
        loop {
            let read = socket.read(&mut buffer).await.unwrap();
            if read == 0 {
                break;
            }
            request.extend_from_slice(&buffer[..read]);
            let Some(head_end) = request.windows(4).position(|window| window == b"\r\n\r\n") else {
                continue;
            };
            let headers = String::from_utf8_lossy(&request[..head_end]);
            let content_length = headers
                .lines()
                .find_map(|line| line.strip_prefix("Content-Length: "))
                .and_then(|value| value.parse::<usize>().ok())
                .unwrap_or(0);
            if request.len() >= head_end + 4 + content_length {
                break;
            }
        }
        let reason = if status == 200 { "OK" } else { "Error" };
        let head = format!(
            "HTTP/1.1 {status} {reason}\r\nContent-Length: {}\r\nConnection: close\r\n{extra}\r\n",
            body.len()
        );
        socket.write_all(head.as_bytes()).await.unwrap();
        socket.write_all(body).await.unwrap();
        request
    }

    /// A captured request's head and its JSON body.
    pub(super) fn request_json(request: Vec<u8>) -> (String, Value) {
        let request = String::from_utf8(request).unwrap();
        let (head, body) = request.split_once("\r\n\r\n").unwrap();
        (head.to_string(), serde_json::from_str(body).unwrap())
    }

    fn webhook(url: String) -> PushConfig {
        let mut config = toml::Table::new();
        config.insert("url".to_string(), toml::Value::String(url));
        PushConfig {
            name: "test_webhook".to_string(),
            push_type: "webhook".to_string(),
            config,
        }
    }

    pub(super) fn config(server_name: &str) -> Config {
        let mut config = Config::default();
        config.server.as_mut().unwrap().name = Some(server_name.to_string());
        config
    }

    #[test]
    fn a_placeholder_inside_the_message_is_left_as_written() {
        assert_eq!(render("{{name}}: {{msg}}", "see {{name}}", "h", str::to_string), "h: see {{name}}");
        assert_eq!(render("{{other}} {{", "m", "h", str::to_string), "{{other}} {{");
    }

    #[test]
    fn test_replace_template_string() {
        let result = replace_template_string("Hello {{name}}, message: {{message}}", "Test message", "my-server");
        assert_eq!(result, "Hello my-server, message: Test message");
        assert_eq!(replace_template_string("{{msg}}", "Test message", "my-server"), "Test message");
    }

    #[test]
    fn test_url_encode() {
        let result = url_encode("hello world");
        assert_eq!(result, "hello%20world");
        assert_eq!(go_url_encode("hello world"), "hello+world");
    }

    #[tokio::test]
    async fn webhook_accepts_a_small_success_response() {
        let push = webhook(local_response(200, b"ok".to_vec()).await);
        assert!(send_notification(&config("test-server"), &push, "Test Message").await.is_ok());
    }

    #[tokio::test]
    async fn webhook_reports_an_http_failure() {
        let push = webhook(local_response(500, b"failed".to_vec()).await);
        let error = send_notification(&config("test-server"), &push, "Test Message").await.unwrap_err();
        assert!(error.to_string().contains("500"));
    }

    /// Answers the requests that come with a status and a `Location`, in turn.
    async fn redirecting(answers: Vec<(u16, &'static str)>) -> (String, tokio::task::JoinHandle<Vec<String>>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let requests = tokio::spawn(async move {
            let mut requests = Vec::new();
            for (status, location) in answers {
                let extra = if location.is_empty() { String::new() } else { format!("Location: {location}\r\n") };
                requests.push(String::from_utf8(answer(&listener, status, &extra, b"").await).unwrap());
            }
            requests
        });
        (url, requests)
    }

    #[tokio::test]
    async fn a_message_is_not_sent_to_where_its_server_moved() {
        for (status, location, webhook) in [
            (301, "https://ntfy.example.invalid/", true),
            (307, "https://ntfy.example.invalid/", true),
            (302, "https://ntfy.example.invalid/", false),
            // The same place, on another scheme or port.
            (302, "http://127.0.0.1:1/hook", true),
        ] {
            let (url, _requests) = redirecting(vec![(status, location)]).await;
            let request = http_client().post(format!("{url}/hook")).json("m");
            let error = send_request(request, webhook).await.unwrap_err().to_string();
            let origin = url::Url::parse(location).unwrap().origin().ascii_serialization();
            assert!(error.contains(&origin), "{status} {location}: {error}");
        }
    }

    #[tokio::test]
    async fn an_answer_that_is_elsewhere_is_read_there() {
        // Google's Apps Script takes the message and answers at another path.
        let (url, requests) = redirecting(vec![(302, "/echo?id=1"), (200, "")]).await;
        send_webhook_notification(&config("h"), &webhook(format!("{url}/exec")), "m").await.unwrap();
        let requests = requests.await.unwrap();
        assert!(requests[0].starts_with("POST /exec "), "{requests:?}");
        assert!(requests[1].starts_with("GET /echo?id=1 "), "{requests:?}");

        // A message in the address goes where the server is now.
        let (url, requests) = redirecting(vec![(301, "/new?m=1"), (200, "")]).await;
        let mut push = webhook(format!("{url}/old?m=1"));
        push.config.insert("method".into(), "GET".into());
        push.config.insert("headers".into(), toml::Value::Table(toml::toml! { X-Key = "k" }));
        send_webhook_notification(&config("h"), &push, "m").await.unwrap();
        let requests = requests.await.unwrap();
        assert!(requests[1].starts_with("GET /new?m=1 ") && requests[1].to_lowercase().contains("x-key: k"), "{requests:?}");
    }

    #[tokio::test(start_paused = true)]
    async fn a_mail_server_that_stops_answering_is_given_up() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let mut mail = PushConfig {
            name: "mail".into(),
            push_type: "smtp".into(),
            config: toml::toml! { host = "127.0.0.1" security = "none" from = "a@example.invalid" to = "b@example.invalid" },
        };
        mail.config.insert("port".into(), i64::from(listener.local_addr().unwrap().port()).into());
        assert!(send_notification(&config("h"), &mail, "m").await.is_err());
    }

    #[tokio::test]
    async fn webhook_refuses_an_oversized_response() {
        let push = webhook(local_response(200, vec![b'x'; MAX_RESPONSE_BYTES + 1]).await);
        let error = send_notification(&config("test-server"), &push, "Test Message").await.unwrap_err();
        assert!(error.to_string().contains("exceeded"));
    }

    #[tokio::test]
    async fn test_send_notification_unknown_type() {
        let push = crate::core::config::PushConfig {
            name: "test_unknown".to_string(),
            push_type: "unknown".to_string(),
            config: toml::Table::new(),
        };

        let result = send_notification(&config("test-server"), &push, "Test Message").await;
        assert!(result.is_ok()); // Should handle unknown type gracefully
    }

    #[tokio::test]
    async fn a_go_webhook_body_and_placeholders_survive_the_request() {
        let (url, request) = local_server(202, b"accepted".to_vec()).await;
        let mut push = webhook(url);
        push.config.insert("expected_http_status".to_string(), TomlValue::Integer(202));
        push.config.insert("body".to_string(), toml::toml! {
            action = "send_group_msg"
            [params]
            message = "{{name}} {{msg}}"
        }.into());

        send_notification(&config("legacy-host"), &push, "CPU: 91%").await.unwrap();
        let request = String::from_utf8(request.await.unwrap()).unwrap();
        assert!(request.starts_with("POST / HTTP/1.1"));
        assert!(request.contains("\"message\":\"legacy-host CPU: 91%\""), "request was {request}");
    }

    fn serverchan(sc_key: &str, extra: &str) -> PushConfig {
        let mut table: toml::Table = toml::from_str(extra).unwrap();
        table.insert("sc_key".to_string(), TomlValue::String(sc_key.to_string()));
        PushConfig {
            name: "sc".to_string(),
            push_type: "serverchan".to_string(),
            config: table,
        }
    }

    #[test]
    fn serverchan_routes_max_sc3_and_turbo_sendkeys() {
        assert_eq!(
            serverchan_endpoint("scx-12345-AbCdEfGhIjKlMnOpQrStUvWx").unwrap(),
            "https://12345.max.ft07.com/scx-12345-AbCdEfGhIjKlMnOpQrStUvWx.send"
        );
        assert_eq!(
            serverchan_endpoint("  scx-12345-AbCdEfGhIjKlMnOpQrStUvWx \n").unwrap(),
            "https://12345.max.ft07.com/scx-12345-AbCdEfGhIjKlMnOpQrStUvWx.send"
        );
        assert_eq!(
            serverchan_endpoint("scx-12345678901234567890-KeepCase_1-2").unwrap(),
            "https://12345678901234567890.max.ft07.com/scx-12345678901234567890-KeepCase_1-2.send"
        );
        assert_eq!(
            serverchan_endpoint("sctp12345tAbCdEf").unwrap(),
            "https://12345.push.ft07.com/send/sctp12345tAbCdEf.send"
        );
        assert_eq!(
            serverchan_endpoint("  sctp12345tAbCdEf  ").unwrap(),
            "https://12345.push.ft07.com/send/sctp12345tAbCdEf.send"
        );
        assert_eq!(
            serverchan_endpoint("SCT12345TAbCdEf").unwrap(),
            "https://sctapi.ftqq.com/SCT12345TAbCdEf.send"
        );
        assert_eq!(
            serverchan_endpoint("scx-12345-a/b?c#d").unwrap(),
            "https://12345.max.ft07.com/scx-12345-a%2Fb%3Fc%23d.send"
        );
        assert_eq!(
            serverchan_endpoint("SCT1/../x?y").unwrap(),
            "https://sctapi.ftqq.com/SCT1%2F..%2Fx%3Fy.send"
        );
        // Case-sensitive prefix check: uppercase SCX- is not treated as scx- Max key
        assert_eq!(
            serverchan_endpoint("SCX-12345-AbCdEf").unwrap(),
            "https://sctapi.ftqq.com/SCX-12345-AbCdEf.send"
        );
    }

    #[test]
    fn serverchan_refuses_invalid_max_and_sc3_sendkeys_without_leaking_key() {
        for bad_key in [
            "scx-0-abc",
            "scx-abc-def",
            "scx-1-",
            "scx-1",
            "scx-123456789012345678901-abc",
            "sctpabc",
            "sctptabc",
            "sctp12345",
            "sctp12345t",
        ] {
            let err = serverchan_endpoint(bad_key).expect_err(bad_key);
            assert!(!err.contains(bad_key), "error leaked sendkey for {bad_key}: {err}");
            assert!(!err.contains("sctapi.ftqq.com"), "unexpected fallback for {bad_key}: {err}");

            let push = serverchan(bad_key, "");
            let validate_err = validate(&push).expect_err(bad_key);
            assert!(!validate_err.contains(bad_key), "validate leaked sendkey for {bad_key}: {validate_err}");
        }
    }

    #[tokio::test]
    async fn serverchan_send_refuses_invalid_max_and_sc3_sendkeys_before_network() {
        for (bad_key, expected_fragment) in [
            ("scx-0-abc", "Invalid ServerChan Max"),
            ("scx-abc-def", "Invalid ServerChan Max"),
            ("scx-1-", "Invalid ServerChan Max"),
            ("scx-1", "Invalid ServerChan Max"),
            ("sctpabc", "Invalid ServerChan3"),
            ("sctp12345", "Invalid ServerChan3"),
            ("sctp12345t", "Invalid ServerChan3"),
        ] {
            let push = serverchan(bad_key, "");
            let err = send_notification(&config("host-a"), &push, "CPU 95%")
                .await
                .expect_err(bad_key);
            let msg = err.to_string();
            assert!(!msg.contains(bad_key), "error leaked sendkey: {msg}");
            assert!(msg.contains(expected_fragment), "unexpected error: {msg}");
        }

        // Legacy Go spelling (`server_chan` + `sckey`) is also validated on save
        let legacy_bad = PushConfig {
            name: "legacy-sc".to_string(),
            push_type: "server_chan".to_string(),
            config: toml::toml! { sckey = "scx-0-abc" },
        };
        let err = validate(&legacy_bad).expect_err("invalid scx- in legacy server_chan");
        assert!(!err.contains("scx-0-abc"), "validate leaked sendkey: {err}");
        assert!(err.contains("Invalid ServerChan Max"), "unexpected error: {err}");
    }

    #[tokio::test]
    async fn serverchan_posts_json_payload_preserving_max_sc3_and_turbo_paths() {
        let cases = [
            (
                "scx-12345-AbCdEfGhIjKlMnOpQrStUvWx",
                "https://12345.max.ft07.com",
                "/scx-12345-AbCdEfGhIjKlMnOpQrStUvWx.send",
            ),
            (
                "sctp12345tAbCdEf",
                "https://12345.push.ft07.com",
                "/send/sctp12345tAbCdEf.send",
            ),
            (
                "SCT12345TAbCdEf",
                "https://sctapi.ftqq.com",
                "/SCT12345TAbCdEf.send",
            ),
        ];

        for (key, expected_origin, expected_path) in cases {
            let endpoint = serverchan_endpoint(key).unwrap();
            assert_eq!(endpoint, format!("{expected_origin}{expected_path}"));

            let (mock_base, request) =
                local_server(200, br#"{"code":0,"message":"ok","data":{}}"#.to_vec()).await;
            let mock_url = format!("{mock_base}{expected_path}");
            let push = serverchan(key, "title = \"Alert on {{name}}\"\ndesp = \"{{message}}\"");
            send_serverchan_to_url(&config("prod-1"), &push, "Disk 95%", &mock_url)
                .await
                .unwrap();

            let (head, body) = request_json(request.await.unwrap());
            assert!(
                head.starts_with(&format!("POST {expected_path} HTTP/1.1")),
                "unexpected request line: {head}"
            );
            assert!(
                head.to_ascii_lowercase().contains("content-type: application/json"),
                "missing json content-type header: {head}"
            );
            assert_eq!(body["title"], "Alert on prod-1");
            assert_eq!(body["desp"], "Disk 95%");
        }
    }

    #[tokio::test]
    async fn serverchan_reports_nonzero_api_code_as_error() {
        let (mock_base, _) =
            local_server(200, br#"{"code":40001,"message":"invalid sendkey"}"#.to_vec()).await;
        let push = serverchan("scx-12345-AbCdEfGhIjKlMnOpQrStUvWx", "");
        let err = send_serverchan_to_url(
            &config("prod-1"),
            &push,
            "Disk 95%",
            &format!("{mock_base}/scx-12345-AbCdEfGhIjKlMnOpQrStUvWx.send"),
        )
        .await
        .unwrap_err();
        assert!(err.to_string().contains("40001"), "{err}");
    }

    #[test]
    fn failed_rule_backs_off_and_advances_round_robin_turn() {
        let record = Record::default();
        let a = Firing {
            rule: "a".into(),
            monitor_type: "cpu".into(),
            matcher: "cpu".into(),
            threshold: ">=80%".into(),
            value: "95%".into(),
            message: "Alert: a".into(),
        };
        let b = Firing {
            rule: "b".into(),
            monitor_type: "disk".into(),
            matcher: "".into(),
            threshold: ">=90%".into(),
            value: "95%".into(),
            message: "Alert: b".into(),
        };
        let firing = [a.clone(), b.clone()];
        let t0 = Instant::now();
        assert_eq!(record.in_turn(&firing)[0].rule, "a");

        // Rule A fails: triggers exponential backoff and moves to back of queue.
        record.failed(t0);
        record.tried(&a, t0);
        assert!(record.waits(t0 + Duration::from_secs(10)));
        assert!(!record.waits(t0 + FIRST_RETRY));
        assert_eq!(record.in_turn(&firing)[0].rule, "b");

        // Second consecutive failure doubles wait; success clears backoff.
        record.failed(t0);
        assert!(record.waits(t0 + FIRST_RETRY));
        assert!(!record.waits(t0 + FIRST_RETRY * 2));
        record.answered();
        assert!(!record.waits(t0));
    }

    #[test]
    fn rate_limiter_reserve_blocks_concurrent_burst_and_rolls_back_on_drop() {
        let limiter = PushRateLimiter::new();
        let window = Duration::from_secs(60);
        let p1 = limiter.try_reserve("ch", 1, window).expect("first reserve succeeds");
        assert!(limiter.try_reserve("ch", 1, window).is_none(), "in-flight blocks burst");
        // Drop without commit rolls back reservation.
        drop(p1);
        let p2 = limiter.try_reserve("ch", 1, window).expect("slot freed after rollback");
        p2.commit();
        assert!(limiter.try_reserve("ch", 1, window).is_none(), "committed slot consumes quota");
    }

    #[tokio::test]
    async fn multi_hop_cross_origin_redirect_permanently_drops_credentials() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        // Server B: first hop redirects to `/final` on the SAME origin B,
        // second hop records the request headers received at `/final`.
        let b = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let b_addr = b.local_addr().unwrap();
        let b_task = tokio::spawn(async move {
            let (mut s1, _) = b.accept().await.unwrap();
            let mut buf = [0u8; 2048];
            let n1 = s1.read(&mut buf).await.unwrap();
            let req1 = String::from_utf8_lossy(&buf[..n1]).into_owned();
            let resp1 = format!(
                "HTTP/1.1 302 Found\r\nLocation: http://{b_addr}/final\r\nContent-Length: 0\r\n\r\n"
            );
            s1.write_all(resp1.as_bytes()).await.unwrap();
            drop(s1);

            let (mut s2, _) = b.accept().await.unwrap();
            let n2 = s2.read(&mut buf).await.unwrap();
            let req2 = String::from_utf8_lossy(&buf[..n2]).into_owned();
            s2.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok").await.unwrap();
            (req1, req2)
        });

        // Server A (different port = different origin) redirects to Server B.
        let a = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let a_addr = a.local_addr().unwrap();
        tokio::spawn(async move {
            let (mut s, _) = a.accept().await.unwrap();
            let mut buf = [0u8; 2048];
            let _ = s.read(&mut buf).await;
            let resp = format!(
                "HTTP/1.1 302 Found\r\nLocation: http://{b_addr}/step1\r\nContent-Length: 0\r\n\r\n"
            );
            let _ = s.write_all(resp.as_bytes()).await;
        });

        let req = http_client()
            .get(format!("http://{a_addr}/start"))
            .header("authorization", "Bearer super-secret-token");
        let resp = send_request(req, true).await.unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        let (req1, req2) = b_task.await.unwrap();
        assert!(!req1.to_ascii_lowercase().contains("super-secret-token"), "hop 1 leaked token: {req1}");
        assert!(!req2.to_ascii_lowercase().contains("super-secret-token"), "hop 2 leaked token: {req2}");
    }
}
