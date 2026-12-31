//! A `wasm` app's backend (`apps::runtime`), as its frame reaches it through
//! the desk's bridge:
//!
//! - `POST /apps/{id}/call {function, args, sudo?}`: one of its `api`
//!   functions → `200 {value}`, or `{error, message}` (4xx).
//! - `POST /apps/{id}/jobs {function, args, sudo?}`: one of its `jobs` as the
//!   app's job (one at a time) → `202` its view.
//! - `GET /apps/{id}/jobs?since=`: the job running or the last: state, lines
//!   after `since`, and once ended `value` or `error`.
//! - `POST /apps/{id}/jobs/cancel`.
//! - `GET /apps/sudo`: whether a sudo password is remembered for the account.
//!
//! `sudo` is `{password, remember}`, sent by the desk after its own dialog
//! (the frame never sees the password): tried first (`sudo_rejected`), held
//! for that call or job only, or kept in memory with Agent mode's for 15
//! minutes when `remember`; an empty one uses the remembered one, else tries
//! without (root, `NOPASSWD`). What reaches the machine also needs the app's
//! approved permission and the transport rule, checked at the moment of use.

use crate::api::WebError;
use crate::api::json::{Json, Max};
use std::sync::Arc;

use ntex::web::{self, HttpRequest, HttpResponse};
use sbm_app_runtime::commands::{CommandCall, CommandDef, CommandError, CommandTarget, params_of};
use sbm_app_runtime::guards::GuardDef;
use sbm_app_runtime::settings::SettingDef;
use serde::Deserialize;
use serde_json::{Map, Value, json};
use zeroize::Zeroizing;

use super::authz;
use super::server::AppState;
use super::ws::audit::{Action, Event, Kind as AuditKind, Outcome as AuditOutcome, client_ip};
use crate::apps::runtime::{Ctx, Failure, Grant, Kind, LoadError, error_code};
use crate::apps::{BeginError, Outcome, Refusal};
use crate::stacks::job::JobState;

async fn as_root(state: &AppState, script: &str, password: Option<&str>) -> Result<(), HttpResponse> {
    let exec = &state.remote_access.exec;
    let out = super::machine::as_root(script, password, exec).await;
    match out {
        Ok(out) if out.exit_code == Some(0) => Ok(()),
        Ok(out) if sbm_parser::script::sudo_password_rejected(&out.stderr) => Err(super::respond::error_u16(403, "sudo_rejected")),
        Ok(out) => {
            let detail: String = out.stderr.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or("").trim().chars().take(300).collect();
            tracing::warn!(exit = ?out.exit_code, %detail, "a change as root failed");
            Err(HttpResponse::Conflict().json(&json!({ "error": "failed", "detail": detail })))
        }
        Err(e) => {
            tracing::warn!("a change as root did not run: {e}");
            Err(super::respond::error_u16(403, "sudo_unavailable"))
        }
    }
}

fn record(req: &HttpRequest, state: &AppState, detail: String) -> impl std::future::Future<Output = ()> {
    let event = Event::new(AuditKind::Machine, Action::Write, AuditOutcome::Ok)
        .remote_ip(client_ip(req, &state.trusted_proxies))
        .detail(detail);
    let db = state.db.clone();
    async move {
        event.record(&db).await;
    }
}

/// A request's body: the parameters are the function's, bounded with it.
pub const MAX_REQUEST: usize = 1 << 20;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Sudo {
    #[serde(default)]
    password: Option<String>,
    #[serde(default)]
    remember: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CallBody {
    function: String,
    #[serde(default)]
    args: Value,
    #[serde(default)]
    sudo: Option<Sudo>,
}

fn refusal(status: u16, error: &str, message: impl Into<String>) -> HttpResponse {
    let message: String = message.into();
    let mut body = json!({ "error": error });
    if !message.is_empty() {
        body["message"] = Value::String(message);
    }
    HttpResponse::builder(ntex::http::StatusCode::from_u16(status).unwrap_or(ntex::http::StatusCode::BAD_REQUEST)).json(&body)
}

fn failure(f: Failure) -> (u16, Refusal) {
    let r = |error: &str, message: String| Refusal { error: error.into(), message };
    match f {
        Failure::Unknown => (404, r("unknownFunction", String::new())),
        Failure::Arguments(m) => (400, r("invalidArgument", m)),
        Failure::App(e) => {
            let (code, message) = error_code(&e);
            let status = match code {
                "invalidArgument" => 400,
                "notFound" => 404,
                "alreadyExists" | "failedPrecondition" => 409,
                "permissionDenied" => 403,
                "resourceExhausted" => 429,
                "unimplemented" => 501,
                "unavailable" => 503,
                "deadlineExceeded" => 504,
                "cancelled" => 499,
                _ => 500,
            };
            (status, r(code, message))
        }
        Failure::Trap(m) => {
            tracing::debug!("app trap: {m}");
            (422, r("trap", String::new()))
        }
        Failure::Deadline => (504, r("deadlineExceeded", String::new())),
        Failure::Cancelled => (499, r("cancelled", String::new())),
    }
}

/// An approved `wasm` app: its backend's digest and what it may reach.
pub(crate) struct Approved {
    pub package_sha256: String,
    pub sha256: String,
    pub permissions: Vec<String>,
    pub exec_allow: Vec<String>,
    pub http_allow: Vec<String>,
    pub settings: Vec<SettingDef>,
    pub commands: Vec<CommandDef>,
    pub guards: Option<GuardDef>,
    /// Whether it carries a verified first-party signature.
    pub first_party: bool,
}

fn commands_and_guards_from_manifest_json(
    manifest_json: &str,
) -> (Vec<CommandDef>, Option<GuardDef>) {
    #[derive(serde::Deserialize)]
    struct Declared {
        #[serde(default)]
        commands: Vec<CommandDef>,
        #[serde(default)]
        guards: Option<GuardDef>,
    }
    serde_json::from_str::<Declared>(manifest_json)
        .map(|m| (m.commands, m.guards))
        .unwrap_or_default()
}

type ApprovedRow = (Option<String>, String, String, String, Option<String>);

pub(crate) async fn approved(state: &AppState, id: &str) -> Result<Option<Approved>, sqlx::Error> {
    let row: Option<ApprovedRow> = sqlx::query_as(
        "SELECT p.approved_permissions, p.manifest, p.sha256, f.sha256, p.signed_by FROM desk_app_package p \
         JOIN desk_app_file f ON f.app_id = p.app_id AND f.path = 'backend.wasm' WHERE p.app_id = ?",
    )
    .bind(id)
    .fetch_optional(&state.db)
    .await?;
    Ok(row.and_then(|(approved, manifest_json, package_sha256, sha256, signed_by)| {
        let (commands, guards) = commands_and_guards_from_manifest_json(&manifest_json);
        Some(Approved {
            package_sha256,
            sha256,
            permissions: serde_json::from_str(&approved?).unwrap_or_default(),
            exec_allow: crate::apps::runtime::exec_allow_from_manifest_json(&manifest_json),
            http_allow: crate::apps::runtime::http_allow_from_manifest_json(&manifest_json),
            settings: crate::apps::settings::declared(&manifest_json),
            commands,
            guards,
            first_party: signed_by
                .as_deref()
                .is_some_and(sbm_app_runtime::sign::is_installed_first_party_key),
        })
    }))
}

/// The sudo password a request may use: tried before anything runs.
async fn password(state: &AppState, user: i64, sudo: Option<Sudo>) -> Result<Option<Zeroizing<String>>, HttpResponse> {
    let Some(sudo) = sudo else { return Ok(None) };
    let given = sudo.password.filter(|p| !p.is_empty()).map(Zeroizing::new);
    let password = given.clone().or_else(|| state.agent.sudo_password(user));
    as_root(state, "true", password.as_deref().map(String::as_str)).await?;
    if sudo.remember && given.is_some() {
        state.agent.remember_sudo(user, given);
    }
    Ok(Some(password.unwrap_or_default()))
}

/// What a request runs with: the app, the account, the permissions, the
/// link it came by, and the sudo password it was given.
async fn prepare(
    req: &HttpRequest,
    state: &Arc<AppState>,
    id: &str,
    body: &mut CallBody,
    kind: Kind,
) -> Result<(Arc<crate::apps::runtime::Backend>, Ctx), HttpResponse> {
    let caller = authz::jwt_caller(req, state).await?;
    let (backend, ctx, _) =
        prepare_with_args(req, state, id, caller, &body.function, body.sudo.take(), kind, |_| Ok(Value::Null)).await?;
    Ok((backend, ctx))
}

#[allow(clippy::too_many_arguments)]
async fn prepare_with_args<F>(
    req: &HttpRequest,
    state: &Arc<AppState>,
    id: &str,
    caller: authz::Caller,
    function: &str,
    sudo: Option<Sudo>,
    kind: Kind,
    build_args: F,
) -> Result<(Arc<crate::apps::runtime::Backend>, Ctx, Value), HttpResponse>
where
    F: FnOnce(&Approved) -> Result<Value, HttpResponse>,
{
    if !(1..=64).contains(&function.len()) {
        return Err(refusal(400, "invalidArgument", "function"));
    }
    // Capture lifecycle epoch BEFORE checking revoked/stopped and loading DB
    // state so a concurrent revocation or removal invalidates this invocation.
    let epoch = state.apps.probe_app_epoch(id);
    if state.apps.revoked(id).is_some() {
        return Err(refusal(403, "appRevoked", ""));
    }
    if state.apps.stopped(id).is_some() {
        return Err(refusal(503, "appStopped", ""));
    }
    let app = match approved(state, id).await {
        Ok(Some(v)) => v,
        Ok(None) => return Err(refusal(404, "notFound", "")),
        Err(e) => return Err(super::respond::internal(&e)),
    };
    let built_args = build_args(&app)?;
    let Approved { sha256: sha, permissions, exec_allow, http_allow, settings, first_party, .. } = app;
    let blobs = state.blobs.clone();
    let blob = sha.clone();
    let backend = state.apps.backend_if_epoch(id, &sha, epoch, move || blobs.read_blocking(&blob).ok().flatten()).await.map_err(|e| {
        if state.apps.probe_app_epoch(id) != epoch {
            return refusal(404, "notFound", "");
        }
        tracing::warn!(app = %id, "app backend: {e}");
        match e {
            // A `wasm` package of API 1 (a core module) is not run any more.
            // TODO: remove once no agent has one installed.
            LoadError::CoreModule => refusal(422, "unsupportedApi", ""),
            LoadError::Invalid(_) => refusal(500, "internal", ""),
        }
    })?;
    if state.apps.probe_app_epoch(id) != epoch {
        return Err(refusal(404, "notFound", ""));
    }
    let ui_ok = kind != Kind::Ui || matches!(function, "spec" | "action" | "card");
    if !ui_ok || !backend.names(kind).contains(&function) {
        return Err(refusal(404, "unknownFunction", ""));
    }
    let reach = caller.check(state, authz::is_secure(req, state)).map_err(|why| why.as_str().to_string());
    if sudo.is_some() {
        if let Err(ref why) = reach {
            return Err(refusal(403, "permissionDenied", why.clone()));
        }
        if !permissions.iter().any(|p| p == "root") {
            return Err(refusal(403, "permissionDenied", "root"));
        }
    }
    let password = password(state, caller.id, sudo).await?;
    if state.apps.probe_app_epoch(id) != epoch {
        return Err(refusal(404, "notFound", ""));
    }
    let grant = Grant {
        state: state.clone(),
        app: id.to_string(),
        user: caller.id,
        permissions,
        exec_allow,
        http_allow,
        settings,
        first_party,
        reach,
    };
    Ok((backend, Ctx::new(grant, password, None, epoch), built_args))
}

pub async fn call(
    req: HttpRequest,
    id: web::types::Path<String>,
    body: Json<CallBody, Max<MAX_REQUEST>>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    let mut body = body.into_inner();
    let Ok(_slot) = state.apps.calls.clone().try_acquire_owned() else {
        return Ok(refusal(429, "unavailable", "busy"));
    };
    let sudo = body.sudo.is_some();
    let (backend, ctx) = match prepare(&req, &state, &id, &mut body, Kind::Call).await {
        Ok(v) => v,
        Err(r) => return Ok(r),
    };
    if sudo {
        record(&req, &state, format!("app {} {} as root", id.as_str(), body.function)).await;
    }
    tracing::info!(app = %id.as_str(), "app call {}", body.function);
    match backend.invoke(Kind::Call, &body.function, &body.args, ctx).await {
        Ok(value) => Ok(HttpResponse::Ok().json(&json!({ "value": value }))),
        Err(f) => {
            let (status, r) = failure(f);
            Ok(refusal(status, &r.error, r.message))
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CommandBody {
    target: CommandTarget,
    #[serde(default)]
    args: Map<String, Value>,
    #[serde(default)]
    sudo: Option<Sudo>,
}

/// `POST /apps/{id}/commands/{command}`: runs a command of the manifest's on
/// this machine and answers what it has to say, `{ "text": null }` when nothing.
pub async fn command(
    req: HttpRequest,
    path: web::types::Path<(String, String)>,
    body: Json<CommandBody, Max<MAX_REQUEST>>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    // Who asks comes first, over an acting link (commands may mutate state and
    // accept secret arguments).
    let caller = require!(authz::acting_caller(&req, &state).await);
    let (id, command) = path.into_inner();
    let CommandBody { target, args, sudo } = body.into_inner();
    let Ok(_slot) = state.apps.calls.clone().try_acquire_owned() else {
        return Ok(refusal(429, "unavailable", "busy"));
    };
    let server_id = (!matches!(target, CommandTarget::Global)).then(|| "local".into());
    let call = CommandCall { command, server_id, target, args };
    let as_root = sudo.is_some();
    let (backend, ctx, validated_args) =
        match prepare_with_args(&req, &state, &id, caller, "run", sudo, Kind::Command, |app| {
            params_of(&app.commands, &call).map_err(|e| match e {
                CommandError::Unknown => refusal(404, "unknownCommand", ""),
                CommandError::WrongContext => refusal(409, "wrongContext", ""),
                CommandError::InvalidTarget(detail) => refusal(400, "invalidTarget", &detail),
                CommandError::Arguments(problems) => {
                    let body = json!({ "error": "invalidArguments", "problems": super::app_settings::problems(problems) });
                    HttpResponse::UnprocessableEntity().json(&body)
                }
            })
        })
        .await
        {
            Ok(v) => v,
            Err(r) => return Ok(r),
        };
    record(&req, &state, format!("app {id} command {}{}", call.command, if as_root { " as root" } else { "" })).await;
    match backend.invoke(Kind::Command, "run", &validated_args, ctx).await {
        Ok(text) => Ok(HttpResponse::Ok().json(&json!({ "text": text }))),
        Err(f) => {
            let (status, r) = failure(f);
            Ok(refusal(status, &r.error, r.message))
        }
    }
}

/// Invokes a native UI function (`sbm:app/ui`: `spec`, `action`, `card`) on an
/// approved `wasm` app and validates the resulting [`sbm_app_runtime::ui`]
/// payload against shared depth, node-count, and metric permission bounds.
pub async fn ui(
    req: HttpRequest,
    id: web::types::Path<String>,
    body: Json<CallBody, Max<MAX_REQUEST>>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    let mut body = body.into_inner();
    let Ok(_slot) = state.apps.calls.clone().try_acquire_owned() else {
        return Ok(refusal(429, "unavailable", "busy"));
    };
    let sudo = body.sudo.is_some();
    let (backend, ctx) = match prepare(&req, &state, &id, &mut body, Kind::Ui).await {
        Ok(v) => v,
        Err(r) => return Ok(r),
    };
    if sudo {
        record(&req, &state, format!("app {} ui.{} as root", id.as_str(), body.function)).await;
    }
    let has_status = ctx.has_status_access();
    let has_network = ctx.has_network_access();
    match backend.invoke(Kind::Ui, &body.function, &body.args, ctx).await {
        Ok(value) => match body.function.as_str() {
            "spec" => {
                let parsed = match &value {
                    Value::String(s) => sbm_app_runtime::ui::parse_ui_spec_str(s),
                    other => sbm_app_runtime::ui::parse_ui_spec(other),
                };
                match parsed {
                    Ok(spec) => {
                        if let Err(msg) = sbm_app_runtime::ui::validate_spec_metric_permissions(
                            &spec,
                            &id,
                            has_status,
                        ) {
                            return Ok(refusal(403, "permissionDenied", msg));
                        }
                        if let Err(msg) = sbm_app_runtime::ui::validate_spec_image_permissions(
                            &spec,
                            has_network,
                        ) {
                            return Ok(refusal(403, "permissionDenied", msg));
                        }
                        Ok(HttpResponse::Ok().json(&json!({ "spec": spec })))
                    }
                    Err(e) => Ok(refusal(422, "invalidUiTree", e)),
                }
            }
            "action" => {
                let parsed = match &value {
                    Value::String(s) => sbm_app_runtime::ui::parse_ui_action_result_str(s),
                    other => sbm_app_runtime::ui::parse_ui_action_result(other),
                };
                match parsed {
                    Ok(result) => Ok(HttpResponse::Ok().json(&json!({ "result": result }))),
                    Err(e) => Ok(refusal(422, "invalidUiTree", e)),
                }
            }
            "card" => {
                if value.is_null() {
                    return Ok(HttpResponse::Ok().json(&json!({ "node": Value::Null })));
                }
                let parsed = match &value {
                    Value::String(s) => sbm_app_runtime::ui::parse_ui_tree_str(s),
                    other => sbm_app_runtime::ui::parse_ui_tree(other),
                };
                match parsed {
                    Ok(node) => {
                        if let Err(msg) = sbm_app_runtime::ui::validate_tree_metric_permissions(
                            &node,
                            &id,
                            has_status,
                        ) {
                            return Ok(refusal(403, "permissionDenied", msg));
                        }
                        if let Err(msg) = sbm_app_runtime::ui::validate_tree_image_permissions(
                            &node,
                            has_network,
                        ) {
                            return Ok(refusal(403, "permissionDenied", msg));
                        }
                        Ok(HttpResponse::Ok().json(&json!({ "node": node })))
                    }
                    Err(e) => Ok(refusal(422, "invalidUiTree", e)),
                }
            }
            _ => Ok(refusal(404, "unknownFunction", "")),
        },
        Err(f) => {
            let (status, r) = failure(f);
            Ok(refusal(status, &r.error, r.message))
        }
    }
}

pub async fn start_job(
    req: HttpRequest,
    id: web::types::Path<String>,
    body: Json<CallBody, Max<MAX_REQUEST>>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    // Symmetric with `cancel_job`: starting a long-running job consumes a host
    // job slot and acts on the machine, so enforce transport security up front.
    require!(authz::acting_caller(&req, &state).await);
    let mut body = body.into_inner();
    let sudo = body.sudo.is_some();
    let (backend, ctx) = match prepare(&req, &state, &id, &mut body, Kind::Job).await {
        Ok(v) => v,
        Err(r) => return Ok(r),
    };
    let Ok(slot) = state.apps.job_slots.clone().try_acquire_owned() else {
        return Ok(refusal(429, "unavailable", "busy"));
    };
    let app_job = match state.apps.begin_if_epoch(&id, &body.function, ctx.expected_epoch()) {
        Ok(job) => job,
        Err(BeginError::StaleEpoch) => return Ok(refusal(404, "notFound", "")),
        Err(BeginError::Busy) => return Ok(refusal(409, "unavailable", "busy")),
    };
    record(&req, &state, format!("app {} job {}{}", id.as_str(), body.function, if sudo { " as root" } else { "" })).await;
    let ctx = ctx.with_job(app_job.clone());
    let (run, args, function) = (app_job.clone(), body.args, body.function);
    tokio::spawn(async move {
        let _slot = slot;
        let answer = backend.invoke(Kind::Job, &function, &args, ctx).await;
        let (state, outcome) = match answer {
            Ok(value) => (JobState::Succeeded, Outcome { value: Some(value), error: None }),
            Err(f) => {
                let cancelled = matches!(f, Failure::Cancelled);
                let (_, r) = failure(f);
                run.job.push(format!("✕ {}{}", r.error, if r.message.is_empty() { String::new() } else { format!(": {}", r.message) }));
                (if cancelled { JobState::Cancelled } else { JobState::Failed }, Outcome { value: None, error: Some(r) })
            }
        };
        let error = outcome.error.as_ref().map(|e| e.error.clone());
        *run.outcome.lock().unwrap_or_else(|p| p.into_inner()) = Some(outcome);
        run.job.finish(state, error);
    });
    Ok(HttpResponse::Accepted().json(&app_job.view(0)))
}

#[derive(Deserialize)]
pub struct JobQuery {
    #[serde(default)]
    since: u64,
}

pub async fn job(
    req: HttpRequest,
    id: web::types::Path<String>,
    query: web::types::Query<JobQuery>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    require!(authz::jwt_caller(&req, &state).await);
    match state.apps.job(&id) {
        Some(j) => Ok(HttpResponse::Ok().json(&j.view(query.since))),
        None => Ok(refusal(404, "notFound", "")),
    }
}

pub async fn cancel_job(req: HttpRequest, id: web::types::Path<String>, state: Arc<AppState>) -> Result<HttpResponse, WebError> {
    // Ending a job (one running as root, mid-way) acts on the machine.
    require!(authz::acting_caller(&req, &state).await);
    match state.apps.job(&id) {
        Some(j) => {
            j.job.cancel();
            Ok(HttpResponse::Accepted().json(&j.view(0)))
        }
        None => Ok(refusal(404, "notFound", "")),
    }
}

pub async fn sudo(req: HttpRequest, state: Arc<AppState>) -> Result<HttpResponse, WebError> {
    let caller = match authz::jwt_caller(&req, &state).await {
        Ok(c) => c,
        Err(r) => return Ok(r),
    };
    Ok(HttpResponse::Ok().json(&json!({ "remembered": state.agent.sudo_password(caller.id).is_some() })))
}

#[derive(Deserialize)]
pub struct MetricsLatestQuery {
    #[serde(default)]
    prefix: String,
}

#[derive(Deserialize)]
pub struct MetricsSeriesQuery {
    key: String,
    #[serde(default)]
    window_secs: u32,
    #[serde(default)]
    labels: Option<String>,
}

fn parse_label_query(raw: Option<&str>) -> Result<Vec<(String, String)>, String> {
    let Some(raw) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(Vec::new());
    };
    if raw.starts_with('[') {
        return serde_json::from_str::<Vec<(String, String)>>(raw)
            .map_err(|e| format!("invalid labels json array: {e}"));
    }
    if raw.starts_with('{') {
        let map = serde_json::from_str::<std::collections::BTreeMap<String, String>>(raw)
            .map_err(|e| format!("invalid labels json object: {e}"))?;
        return Ok(map.into_iter().collect());
    }
    let mut out = Vec::new();
    for part in raw.split(',') {
        let Some((k, v)) = part.split_once('=') else {
            return Err(format!("expected key=value label pair, got `{part}`"));
        };
        out.push((k.trim().to_string(), v.trim().to_string()));
    }
    Ok(out)
}

/// `GET /api/v1/apps/metrics?prefix=` — returns latest metric samples from the
/// shared plugin + core `MetricStore`.
pub async fn metrics_latest(
    req: HttpRequest,
    query: web::types::Query<MetricsLatestQuery>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    require!(authz::jwt_caller(&req, &state).await);
    let (revision, samples) = state
        .apps
        .metrics
        .host_query_latest_with_revision("local", &query.prefix);
    Ok(HttpResponse::Ok().json(&json!({
        "revision": revision,
        "samples": samples,
    })))
}

/// `GET /api/v1/apps/metrics/series?key=&window_secs=&labels=` — returns
/// ring-buffer time-series points for one exact `(key, labels)` series.
pub async fn metrics_series(
    req: HttpRequest,
    query: web::types::Query<MetricsSeriesQuery>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    require!(authz::jwt_caller(&req, &state).await);
    if query.key.trim().is_empty() {
        return Ok(refusal(400, "invalidArgument", "key"));
    }
    let labels = match parse_label_query(query.labels.as_deref()) {
        Ok(l) => l,
        Err(msg) => return Ok(refusal(400, "invalidArgument", msg)),
    };
    let (revision, mem_points) = match state.apps.metrics.host_query_series_with_revision(
        "local",
        &query.key,
        labels.clone(),
        query.window_secs,
    ) {
        Ok(res) => res,
        Err(err) => {
            let (code, message) = error_code(&err);
            return Ok(refusal(400, code, message));
        }
    };
    let points = if query.key.starts_with("plugin.") {
        match crate::apps::store::extract_plugin_id(&query.key) {
            Some(plugin_id) => {
                let (installed, has_metrics) =
                    crate::api::apps::app_metrics_state(&state.db, plugin_id).await;
                if !installed || !has_metrics {
                    Vec::new()
                } else {
                    let now_ms = std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .map_or(0, |d| d.as_millis() as u64);
                    let needs_db = query.window_secs == 0
                        || query.window_secs > 900
                        || mem_points.is_empty()
                        || mem_points.first().is_some_and(|p| {
                            p.ts_ms
                                > now_ms
                                    .saturating_sub(u64::from(query.window_secs) * 1000)
                                    .saturating_add(60_000)
                        });
                    if needs_db {
                        match state
                            .apps
                            .stores
                            .query_metric_series_window(
                                plugin_id,
                                &query.key,
                                &labels,
                                query.window_secs,
                                crate::apps::store::DEFAULT_MAX_POINTS,
                            )
                            .await
                        {
                            Ok(persisted) if !persisted.is_empty() => {
                                crate::apps::store::merge_series(
                                    persisted,
                                    mem_points,
                                    crate::apps::store::DEFAULT_MAX_POINTS,
                                )
                            }
                            Ok(_) => mem_points,
                            Err(e) => {
                                tracing::warn!(
                                    key = %query.key,
                                    "query plugin store series failed: {e:?}"
                                );
                                mem_points
                            }
                        }
                    } else {
                        mem_points
                    }
                }
            }
            None => mem_points,
        }
    } else {
        mem_points
    };
    Ok(HttpResponse::Ok().json(&json!({
        "revision": revision,
        "points": points,
    })))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetScheduleBody {
    task_id: String,
    #[serde(default)]
    cadence: Option<sbm_app_runtime::background::TaskCadence>,
}

async fn require_background_app(state: &AppState, id: &str) -> Result<(), HttpResponse> {
    let permissions = match approved(state, id).await {
        Ok(Some(app)) => app.permissions,
        Ok(None) => return Err(refusal(404, "notFound", "")),
        Err(e) => return Err(super::respond::internal(&e)),
    };
    if !permissions.iter().any(|p| p == "background") {
        return Err(refusal(403, "permissionDenied", "background"));
    }
    Ok(())
}

fn app_err_response(e: sbm_app_runtime::runtime::AppError) -> HttpResponse {
    let (status, r) = failure(Failure::App(e));
    refusal(status, &r.error, r.message)
}

/// `GET /api/v1/apps/{id}/schedules`: lists persisted background task schedules
/// for an approved plugin holding the `background` permission.
pub async fn list_schedules(
    req: HttpRequest,
    id: web::types::Path<String>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    require!(authz::acting_caller(&req, &state).await);
    require!(require_background_app(&state, &id).await);
    match crate::apps::background::list_schedules(&state.db, &id).await {
        Ok(schedules) => Ok(HttpResponse::Ok().json(&json!({ "schedules": schedules }))),
        Err(e) => Ok(app_err_response(e)),
    }
}

/// `PUT /api/v1/apps/{id}/schedules`: creates, updates, or disables a plugin
/// background task schedule on this Monitor.
pub async fn set_schedule(
    req: HttpRequest,
    id: web::types::Path<String>,
    body: Json<SetScheduleBody, Max<4096>>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    require!(authz::acting_caller(&req, &state).await);
    if state.apps.revoked(&id).is_some() {
        return Ok(refusal(403, "appRevoked", ""));
    }
    if state.apps.stopped(&id).is_some() {
        return Ok(refusal(503, "appStopped", ""));
    }
    require!(require_background_app(&state, &id).await);
    let body = body.into_inner();
    match crate::apps::background::set_schedule(&state, &id, &body.task_id, body.cadence).await {
        Ok(schedules) => {
            let mode = match body.cadence {
                Some(sbm_app_runtime::background::TaskCadence::Weekly { .. }) => "weekly",
                Some(sbm_app_runtime::background::TaskCadence::Monthly { .. }) => "monthly",
                None => "off",
            };
            record(
                &req,
                &state,
                format!("app schedule {} {} {mode}", id.as_str(), body.task_id),
            )
            .await;
            Ok(HttpResponse::Ok().json(&json!({ "schedules": schedules })))
        }
        Err(e) => Ok(app_err_response(e)),
    }
}

/// `POST /api/v1/apps/{id}/schedules/{task_id}/run`: triggers a declared
/// background task asynchronously on this Monitor in unattended mode.
pub async fn run_schedule_now(
    req: HttpRequest,
    path: web::types::Path<(String, String)>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    require!(authz::acting_caller(&req, &state).await);
    let (id, task_id) = path.into_inner();
    if state.apps.revoked(&id).is_some() {
        return Ok(refusal(403, "appRevoked", ""));
    }
    if state.apps.stopped(&id).is_some() {
        return Ok(refusal(503, "appStopped", ""));
    }
    require!(require_background_app(&state, &id).await);
    match crate::apps::background::run_task_now_with_ip(
        &state,
        &id,
        &task_id,
        client_ip(&req, &state.trusted_proxies),
    )
    .await
    {
        Ok(()) => Ok(HttpResponse::Accepted().json(&json!({ "started": true }))),
        Err(e) => Ok(app_err_response(e)),
    }
}

#[derive(Deserialize)]
pub struct DepsQuery {
    #[serde(default)]
    locale: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DepsPlanBody {
    tools: Vec<String>,
    #[serde(default)]
    locale: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DepsInstallBody {
    tools: Vec<String>,
    #[serde(default)]
    locale: Option<String>,
    #[serde(default)]
    sudo: Option<Sudo>,
    #[serde(default)]
    expected_packages: Option<Vec<String>>,
}

async fn load_app_dependencies(
    state: &AppState,
    id: &str,
) -> Result<Vec<sbm_app_runtime::deps::ManifestDependency>, HttpResponse> {
    if state.apps.revoked(id).is_some() {
        return Err(refusal(403, "appRevoked", ""));
    }
    if state.apps.stopped(id).is_some() {
        return Err(refusal(503, "appStopped", ""));
    }
    let row: Option<(String, Option<String>)> = sqlx::query_as(
        "SELECT manifest, approved_permissions FROM desk_app_package WHERE app_id = ?",
    )
    .bind(id)
    .fetch_optional(&state.db)
    .await
    .map_err(|e| super::respond::internal(&e))?;
    let Some((manifest_raw, approved_perms)) = row else {
        return Err(refusal(404, "notFound", ""));
    };
    if approved_perms.is_none() {
        return Err(refusal(403, "permissionDenied", "notApproved"));
    }
    let manifest: sbm_app_runtime::package::Manifest = serde_json::from_str(&manifest_raw)
        .map_err(|_| refusal(500, "internal", "invalidManifest"))?;
    sbm_app_runtime::deps::validate_dependencies(&manifest.dependencies)
        .map_err(|e| refusal(422, "invalidDependencies", e))?;
    Ok(manifest.dependencies)
}

async fn probe_local_dependencies(
    state: &AppState,
    deps: &[sbm_app_runtime::deps::ManifestDependency],
    locale: &str,
) -> Result<sbm_app_runtime::deps::DepCheckReport, HttpResponse> {
    #[cfg(windows)]
    {
        let _ = state;
        let deps = deps.to_vec();
        let locale = locale.to_string();
        tokio::task::spawn_blocking(move || {
            sbm_app_runtime::deps::probe_local_windows(&deps, &locale)
        })
        .await
        .map_err(|e| refusal(500, "internal", e.to_string()))?
        .map_err(|e| refusal(500, "internal", e))
    }
    #[cfg(not(windows))]
    {
        let script = sbm_app_runtime::deps::build_probe_script(deps)
            .map_err(|e| refusal(400, "invalidArgument", e))?;
        let out = super::machine::as_self(&script, &state.remote_access.exec)
            .await
            .map_err(|e| refusal(503, "unavailable", e.to_string()))?;
        sbm_app_runtime::deps::parse_probe_output(deps, &out.stdout, locale)
            .map_err(|e| refusal(500, "internal", e))
    }
}

/// Validates a requested dependency installation against both the freshly
/// probed `report` status (`Missing` + `can_auto_install`) and the manifest,
/// plus optional `expected_packages` from the user's previewed plan.
fn plan_validated_deps_install(
    deps: &[sbm_app_runtime::deps::ManifestDependency],
    report: &sbm_app_runtime::deps::DepCheckReport,
    tools: &[String],
    expected_packages: Option<&[String]>,
) -> Result<(sbm_app_runtime::deps::DepInstallPlan, String), HttpResponse> {
    let preview = sbm_app_runtime::deps::plan_install(report, tools)
        .map_err(|e| refusal(400, "invalidArgument", e))?;
    if !preview.can_auto_install {
        return Err(refusal(400, "invalidArgument", "manualOnly"));
    }
    let plan = sbm_app_runtime::deps::plan_auto_install_from_manifest(deps, &report.host, tools)
        .map_err(|e| refusal(400, "invalidArgument", e))?;
    if let Some(expected) = expected_packages
        && plan.packages != expected
    {
        return Err(refusal(409, "conflict", "planChanged"));
    }
    let Some(root_script) = plan.root_script.clone() else {
        return Err(refusal(400, "invalidArgument", "manualOnly"));
    };
    Ok((plan, root_script))
}

/// `GET /api/v1/apps/{id}/deps`: probes server-side CLI dependencies declared
/// in an approved app's `manifest.json` using a single non-root host command.
pub async fn deps_check(
    req: HttpRequest,
    id: web::types::Path<String>,
    query: web::types::Query<DepsQuery>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    // Runs a host shell probe via `machine::as_self`, so require acting_caller.
    require!(authz::acting_caller(&req, &state).await);
    let deps = match load_app_dependencies(&state, &id).await {
        Ok(d) => d,
        Err(r) => return Ok(r),
    };
    if deps.is_empty() {
        return Ok(HttpResponse::Ok().json(&json!({ "report": Value::Null })));
    }
    let Ok(_permit) = state.apps.calls.clone().try_acquire_owned() else {
        return Ok(refusal(429, "unavailable", "busy"));
    };
    let locale = query.locale.as_deref().unwrap_or("en");
    let report = match probe_local_dependencies(&state, &deps, locale).await {
        Ok(r) => r,
        Err(r) => return Ok(r),
    };
    Ok(HttpResponse::Ok().json(&json!({ "report": report })))
}

/// `POST /api/v1/apps/{id}/deps/plan`: returns the exact preview command and
/// deduplicated package list for the caller's selected `tools`.
pub async fn deps_plan(
    req: HttpRequest,
    id: web::types::Path<String>,
    body: Json<DepsPlanBody, Max<8192>>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    require!(authz::acting_caller(&req, &state).await);
    let deps = match load_app_dependencies(&state, &id).await {
        Ok(d) => d,
        Err(r) => return Ok(r),
    };
    let Ok(_permit) = state.apps.calls.clone().try_acquire_owned() else {
        return Ok(refusal(429, "unavailable", "busy"));
    };
    let body = body.into_inner();
    let locale = body.locale.as_deref().unwrap_or("en");
    let report = match probe_local_dependencies(&state, &deps, locale).await {
        Ok(r) => r,
        Err(r) => return Ok(r),
    };
    let preview = match sbm_app_runtime::deps::plan_install(&report, &body.tools) {
        Ok(p) => p,
        Err(e) => return Ok(refusal(400, "invalidArgument", e)),
    };
    let mut plan = if preview.can_auto_install {
        match sbm_app_runtime::deps::plan_auto_install_from_manifest(
            &deps,
            &report.host,
            &body.tools,
        ) {
            Ok(p) => p,
            Err(e) => return Ok(refusal(400, "invalidArgument", e)),
        }
    } else {
        preview
    };
    plan.root_script = None;
    Ok(HttpResponse::Ok().json(&json!({ "plan": plan })))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum DepsSudoProbeOutcome {
    Ready,
    PasswordRequired,
    Unavailable,
}

fn classify_deps_sudo_probe(exit_code: Option<i32>, stderr: &str) -> DepsSudoProbeOutcome {
    if exit_code == Some(0) {
        DepsSudoProbeOutcome::Ready
    } else if sbm_parser::script::sudo_password_rejected(stderr) {
        DepsSudoProbeOutcome::PasswordRequired
    } else {
        DepsSudoProbeOutcome::Unavailable
    }
}

/// `POST /api/v1/apps/{id}/deps/install`: installs selected manifest-declared
/// dependencies as a host-mediated streaming job without granting the plugin
/// `root` permission.
pub async fn deps_install(
    req: HttpRequest,
    id: web::types::Path<String>,
    body: Json<DepsInstallBody, Max<8192>>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    let caller = match authz::acting_caller(&req, &state).await {
        Ok(c) => c,
        Err(r) => return Ok(r),
    };
    let epoch = state.apps.probe_app_epoch(&id);
    let deps = match load_app_dependencies(&state, &id).await {
        Ok(d) => d,
        Err(r) => return Ok(r),
    };
    let mut body = body.into_inner();
    let locale = body.locale.as_deref().unwrap_or("en");
    let report = {
        let Ok(_permit) = state.apps.calls.clone().try_acquire_owned() else {
            return Ok(refusal(429, "unavailable", "busy"));
        };
        match probe_local_dependencies(&state, &deps, locale).await {
            Ok(r) => r,
            Err(r) => return Ok(r),
        }
    };
    let (plan, root_script) = match plan_validated_deps_install(
        &deps,
        &report,
        &body.tools,
        body.expected_packages.as_deref(),
    ) {
        Ok(v) => v,
        Err(r) => return Ok(r),
    };

    // Host-mediated sudo resolution (never requires the plugin itself to hold `root`).
    let sudo_pw: Option<Zeroizing<String>> = if report.host.is_root {
        Some(Zeroizing::new(String::new()))
    } else if body.sudo.is_some() {
        match password(&state, caller.id, body.sudo.take()).await {
            Ok(pw) => pw,
            Err(r) => return Ok(r),
        }
    } else {
        // Honor a remembered sudo password or passwordless sudo. Distinguish
        // password-rejected / password-required from a missing or unusable `sudo`
        // binary (e.g. `sudo: not found`, non-sudoers, `no_new_privs`) so missing
        // `sudo` returns `sudo_unavailable` directly without wiping any remembered
        // password, while a stale remembered password is forgotten cleanly.
        let remembered = state.agent.sudo_password(caller.id);
        match super::machine::as_root(
            "true",
            remembered.as_deref().map(String::as_str),
            &state.remote_access.exec,
        )
        .await
        {
            Ok(out) => match classify_deps_sudo_probe(out.exit_code, &out.stderr) {
                DepsSudoProbeOutcome::Ready => Some(remembered.unwrap_or_default()),
                DepsSudoProbeOutcome::PasswordRequired => {
                    if remembered.is_some() {
                        state.agent.remember_sudo(caller.id, None);
                    }
                    return Ok(refusal(403, "permissionDenied", "sudo"));
                }
                DepsSudoProbeOutcome::Unavailable => {
                    let detail = out.stderr.trim();
                    tracing::warn!(exit = ?out.exit_code, %detail, "deps install sudo unavailable");
                    return Ok(super::respond::error_u16(403, "sudo_unavailable"));
                }
            },
            Err(e) => {
                tracing::warn!("deps install root probe did not run: {e}");
                return Ok(super::respond::error_u16(403, "sudo_unavailable"));
            }
        }
    };

    if state.apps.probe_app_epoch(&id) != epoch {
        return Ok(refusal(404, "notFound", ""));
    }
    let Ok(slot) = state.apps.job_slots.clone().try_acquire_owned() else {
        return Ok(refusal(429, "unavailable", "busy"));
    };
    let app_job = match state.apps.begin_if_epoch(&id, "installDeps", epoch) {
        Ok(job) => job,
        Err(BeginError::StaleEpoch) => return Ok(refusal(404, "notFound", "")),
        Err(BeginError::Busy) => return Ok(refusal(409, "unavailable", "busy")),
    };

    record(
        &req,
        &state,
        format!("app {} install deps: {}", id.as_str(), plan.packages.join(" ")),
    )
    .await;

    let run = app_job.clone();
    let display_cmd = plan.display_command;
    tokio::spawn(async move {
        let _slot = slot;
        run.record_output(format!("$ {display_cmd}"));
        #[cfg(unix)]
        let prepared = {
            let script_owned = root_script;
            match tokio::task::spawn_blocking(move || {
                crate::apps::runtime::private_script_invocation(&script_owned)
            })
            .await
            {
                Ok(res) => res,
                Err(e) => Err(sbm_app_runtime::runtime::AppError::Internal(e.to_string())),
            }
        };
        #[cfg(not(unix))]
        let prepared: Result<((), String), sbm_app_runtime::runtime::AppError> =
            Ok(((), root_script));

        let (state_out, outcome) = match prepared {
            Ok((_guard, invocation)) => {
                match crate::apps::runtime::streamed(
                    sudo_pw,
                    &invocation,
                    None,
                    crate::apps::runtime::JOB_SCRIPT_TIMEOUT,
                    run.job.cancel_token(),
                    |_, line| run.record_output(line),
                )
                .await
                {
                    Ok(0) => (
                        JobState::Succeeded,
                        Outcome { value: Some(json!(0)), error: None },
                    ),
                    Ok(code) => {
                        let msg = format!("exit {code}");
                        run.job.push(format!("✕ {msg}"));
                        (
                            JobState::Failed,
                            Outcome {
                                value: Some(json!(code)),
                                error: Some(Refusal { error: "installFailed".into(), message: msg }),
                            },
                        )
                    }
                    Err(e) => {
                        let cancelled = matches!(e, sbm_app_runtime::runtime::AppError::Cancelled);
                        let (_, r) = failure(Failure::App(e));
                        run.job.push(format!(
                            "✕ {}{}",
                            r.error,
                            if r.message.is_empty() {
                                String::new()
                            } else {
                                format!(": {}", r.message)
                            }
                        ));
                        (
                            if cancelled { JobState::Cancelled } else { JobState::Failed },
                            Outcome { value: None, error: Some(r) },
                        )
                    }
                }
            }
            Err(e) => {
                let (_, r) = failure(Failure::App(e));
                run.job.push(format!("✕ {}: {}", r.error, r.message));
                (JobState::Failed, Outcome { value: None, error: Some(r) })
            }
        };
        let error = outcome.error.as_ref().map(|e| e.error.clone());
        *run.outcome.lock().unwrap_or_else(|p| p.into_inner()) = Some(outcome);
        run.job.finish(state_out, error);
    });

    Ok(HttpResponse::Accepted().json(&app_job.view(0)))
}

#[cfg(test)]
mod deps_tests {
    use std::collections::BTreeMap;

    use sbm_app_runtime::deps::{ManifestDependency, parse_probe_output};

    use super::*;

    fn dep(tool: &str, required: bool, manual_only: bool) -> ManifestDependency {
        ManifestDependency {
            tool: tool.into(),
            required,
            group: None,
            purpose: None,
            os: vec!["linux".into()],
            packages: BTreeMap::new(),
            manual_only,
        }
    }

    #[test]
    fn plan_validated_deps_install_rejects_outdated_manual_and_package_drift() {
        let deps = vec![
            dep("lsblk", true, false),
            dep("smartctl", false, false),
            dep("zpool", false, true),
        ];
        let stdout = "\
### os
Linux
### uid
0
### os_release
ID=debian
PRETTY_NAME=\"Debian 12\"
### pm
apt-get
### tools
ok lsblk
missing smartctl
missing zpool
### checks
lsblk outdated
### end
";
        let report = parse_probe_output(&deps, stdout, "en").expect("probe parse");

        // Outdated tool must be refused even though it is declared in manifest.
        let outdated_err =
            plan_validated_deps_install(&deps, &report, &["lsblk".into()], None).unwrap_err();
        assert_eq!(outdated_err.status().as_u16(), 400);

        // Manual-only tool must be refused.
        let manual_err =
            plan_validated_deps_install(&deps, &report, &["zpool".into()], None).unwrap_err();
        assert_eq!(manual_err.status().as_u16(), 400);

        // Expected packages drift (TOCTOU guard) returns 409 conflict.
        let drift_err = plan_validated_deps_install(
            &deps,
            &report,
            &["smartctl".into()],
            Some(&["other-pkg".into()]),
        )
        .unwrap_err();
        assert_eq!(drift_err.status().as_u16(), 409);

        // Valid missing auto-installable tool succeeds with matching expected packages.
        let (plan, script) = plan_validated_deps_install(
            &deps,
            &report,
            &["smartctl".into()],
            Some(&["smartmontools".into()]),
        )
        .expect("valid auto install");
        assert_eq!(plan.packages, vec!["smartmontools"]);
        assert!(script.contains("apt-get install -y -- smartmontools"));
    }

    #[test]
    fn classify_deps_sudo_probe_distinguishes_missing_sudo_from_password_rejection() {
        assert_eq!(
            classify_deps_sudo_probe(Some(0), ""),
            DepsSudoProbeOutcome::Ready
        );
        assert_eq!(
            classify_deps_sudo_probe(Some(1), "sudo: a password is required\n"),
            DepsSudoProbeOutcome::PasswordRequired
        );
        assert_eq!(
            classify_deps_sudo_probe(
                Some(1),
                "Sorry, try again.\nsudo: 1 incorrect password attempt\n"
            ),
            DepsSudoProbeOutcome::PasswordRequired
        );
        assert_eq!(
            classify_deps_sudo_probe(Some(127), "env: 'sudo': No such file or directory\n"),
            DepsSudoProbeOutcome::Unavailable
        );
        assert_eq!(
            classify_deps_sudo_probe(Some(1), "e2e is not in the sudoers file.\n"),
            DepsSudoProbeOutcome::Unavailable
        );
    }
}
