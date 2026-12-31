//! Installed apps asked before something is done to this machine
//! (`sbm:app/guards`), for the panel or an MCP client. What a command line does,
//! Agent mode's included, is not asked about.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use ntex::web::HttpResponse;
use sbm_app_runtime::guards::{
    GUARD_PERMISSION, GuardDef, GuardKind, GuardedAction, Objection, OnFailure, TargetAction, ask_all,
};
use sbm_app_runtime::package::Manifest;
use sbm_app_runtime::runtime::{AppError, InvokeError, wait_cancelled};
use serde_json::{Value, json};
use tokio::time::{Instant, timeout_at};

/// Independent short timeout for DB reconciliation after a guard call ends, so
/// an exhausted guard wall deadline still checks whether the app was removed.
const RECONCILE_BUDGET: Duration = Duration::from_secs(2);

use crate::api::app_backend::approved;
use crate::api::server::AppState;
use crate::apps::hooks::LOCAL;
use crate::apps::runtime::{Ctx, Grant};

/// An app that guards something.
struct Guard {
    app_id: String,
    title: String,
    def: Arc<Mutex<GuardDef>>,
}

/// Whether the apps that guard [action] let it be done; else those that object.
pub async fn check(state: &Arc<AppState>, action: &GuardedAction) -> Result<(), Vec<Objection>> {
    let kind = action.kind();
    let guards = guards(state, kind).await.map_err(|e| {
        tracing::error!("guards: {e}");
        vec![Objection { id: "serverbox.monitor".into(), title: "ServerBox Monitor".into(), reason: None }]
    })?;
    let params = Arc::new(action.params(LOCAL));
    let calls = guards
        .into_iter()
        .map(|guard| {
            let call = ask(state.clone(), guard.app_id.clone(), kind, guard.def.clone(), params.clone());
            (guard, call)
        })
        .collect();
    let objections: Vec<_> = ask_all(calls)
        .await
        .into_iter()
        .filter_map(|(guard, answer)| {
            if let Err(e) = &answer {
                tracing::warn!(app = %guard.app_id, "guard failed: {e:?}");
            }
            let def = guard.def.lock().unwrap_or_else(|e| e.into_inner()).clone();
            def.objection(&guard.app_id, &guard.title, answer)
        })
        .collect();
    if objections.is_empty() { Ok(()) } else { Err(objections) }
}

/// The approved apps that guard actions of [kind], by id.
///
/// Withdrawn apps (`revoked`) are always skipped; tripped apps (`stopped`) are
/// only skipped when their guard is fail-open (`OnFailure::Allow`), so faults
/// in another export can never silently turn an `onFailure: "deny"` guard
/// fail-open.
async fn guards(state: &AppState, kind: GuardKind) -> Result<Vec<Guard>, sqlx::Error> {
    let rows: Vec<(String, String, String)> = sqlx::query_as(
        "SELECT app_id, manifest, approved_permissions FROM desk_app_package \
         WHERE approved_permissions IS NOT NULL AND json_extract(manifest, '$.guards') IS NOT NULL ORDER BY app_id",
    )
    .fetch_all(&state.db)
    .await?;
    let guards = rows.into_iter().filter(|(app_id, _, _)| state.apps.revoked(app_id).is_none()).filter_map(|(app_id, manifest, perms)| {
        let perms: Vec<String> = serde_json::from_str(&perms).ok()?;
        if !perms.iter().any(|p| p == GUARD_PERMISSION) {
            return None;
        }
        let manifest: Manifest = serde_json::from_str(&manifest).ok()?;
        let title = manifest.title_for("en");
        let def = manifest.guards.filter(|g| g.actions.contains(&kind))?;
        if state.apps.stopped(&app_id).is_some() && def.on_failure == OnFailure::Allow {
            return None;
        }
        Some(Guard { app_id, title, def: Arc::new(Mutex::new(def)) })
    });
    Ok(guards.collect())
}

enum Reconciled {
    Final(Result<Value, InvokeError>),
    /// The app was replaced by a live version that still guards this kind while
    /// the call was cancelled; retry once under the new epoch if budget remains.
    Retry,
}

/// Reconciles a guard outcome against live app state before applying
/// `def_slot.objection`: if the app was withdrawn, removed, unapproved, lost
/// `"guard"`, or stopped guarding [kind] while in flight, returns `allow`;
/// when stopped by the circuit breaker, fail-open guards allow while
/// fail-closed guards keep refusing. Uses a fresh [`RECONCILE_BUDGET`] so an
/// exhausted guard deadline still verifies whether the app was uninstalled.
async fn reconcile_outcome(
    state: &AppState,
    app_id: &str,
    kind: GuardKind,
    def_slot: &Mutex<GuardDef>,
    allow_retry: bool,
    outcome: Result<Value, InvokeError>,
) -> Reconciled {
    if matches!(&outcome, Ok(v) if v["tag"] == "allow") {
        return Reconciled::Final(outcome);
    }
    if state.apps.revoked(app_id).is_some() {
        return Reconciled::Final(Ok(json!({ "tag": "allow" })));
    }
    let lookup = match timeout_at(Instant::now() + RECONCILE_BUDGET, approved(state, app_id)).await {
        Ok(Ok(app)) => app,
        Ok(Err(e)) => {
            return Reconciled::Final(if outcome.is_ok() {
                outcome
            } else {
                Err(InvokeError::Trap(e.to_string()))
            });
        }
        Err(_) => {
            return Reconciled::Final(if outcome.is_ok() {
                outcome
            } else {
                Err(InvokeError::DeadlineExceeded)
            });
        }
    };
    let Some(app) = lookup else {
        return Reconciled::Final(Ok(json!({ "tag": "allow" })));
    };
    if !app.permissions.iter().any(|p| p == GUARD_PERMISSION) {
        return Reconciled::Final(Ok(json!({ "tag": "allow" })));
    }
    let Some(current_def) = app.guards.filter(|g| g.actions.contains(&kind)) else {
        return Reconciled::Final(Ok(json!({ "tag": "allow" })));
    };
    let fail_closed = current_def.on_failure == OnFailure::Deny;
    *def_slot.lock().unwrap_or_else(|e| e.into_inner()) = current_def;
    if state.apps.stopped(app_id).is_some() {
        if fail_closed {
            // Preserve an explicit deny reason produced before a concurrent
            // breaker trip rather than degrading it to an empty failure reason.
            if matches!(&outcome, Ok(v) if v["tag"] == "deny" && v["val"].is_string()) {
                return Reconciled::Final(outcome);
            }
            return Reconciled::Final(Err(InvokeError::Trap("app stopped".into())));
        }
        return Reconciled::Final(Ok(json!({ "tag": "allow" })));
    }
    if allow_retry && matches!(outcome, Err(InvokeError::Cancelled)) {
        return Reconciled::Retry;
    }
    Reconciled::Final(outcome)
}

async fn ask(
    state: Arc<AppState>,
    app_id: String,
    kind: GuardKind,
    def_slot: Arc<Mutex<GuardDef>>,
    params: Arc<Value>,
) -> Result<Value, InvokeError> {
    let initial_def = def_slot.lock().unwrap_or_else(|e| e.into_inner()).clone();
    let deadline = Instant::now() + initial_def.timeout();
    let outcome = ask_once(&state, &app_id, kind, &def_slot, &params, deadline).await;
    match reconcile_outcome(&state, &app_id, kind, &def_slot, true, outcome).await {
        Reconciled::Final(res) => res,
        Reconciled::Retry => {
            if Instant::now() >= deadline {
                return Err(InvokeError::Cancelled);
            }
            let retried = ask_once(&state, &app_id, kind, &def_slot, &params, deadline).await;
            match reconcile_outcome(&state, &app_id, kind, &def_slot, false, retried).await {
                Reconciled::Final(res) => res,
                Reconciled::Retry => Err(InvokeError::Cancelled),
            }
        }
    }
}

async fn ask_once(
    state: &Arc<AppState>,
    app_id: &str,
    kind: GuardKind,
    def_slot: &Mutex<GuardDef>,
    params: &Value,
    deadline: Instant,
) -> Result<Value, InvokeError> {
    let failed = |e: String| InvokeError::Trap(e);
    // Before the package is read: a replacement or halt meanwhile ends the call.
    let epoch = state.apps.probe_app_epoch(app_id);
    if state.apps.revoked(app_id).is_some() {
        return Ok(json!({ "tag": "allow" }));
    }
    if state.apps.stopped(app_id).is_some() {
        return Err(InvokeError::Trap("app stopped".into()));
    }
    let Some(cancel) = state.apps.background_cancel_rx_if_epoch(app_id, epoch) else {
        return Err(InvokeError::Cancelled);
    };
    let app = match timeout_at(deadline, approved(state, app_id)).await {
        Ok(Ok(Some(app))) => app,
        Ok(Ok(None)) => return Ok(json!({ "tag": "allow" })),
        Ok(Err(e)) => return Err(failed(e.to_string())),
        Err(_) => return Err(InvokeError::DeadlineExceeded),
    };
    if !app.permissions.iter().any(|p| p == GUARD_PERMISSION) {
        return Ok(json!({ "tag": "allow" }));
    }
    let Some(current_def) = app.guards.filter(|g| g.actions.contains(&kind)) else {
        return Ok(json!({ "tag": "allow" }));
    };
    *def_slot.lock().unwrap_or_else(|e| e.into_inner()) = current_def.clone();
    let effective_deadline = deadline.min(Instant::now() + current_def.timeout());
    let Some(app_sem) = state.apps.guard_app_semaphore_if_epoch(app_id, epoch) else {
        return Err(InvokeError::Cancelled);
    };
    let mut wait_cancel = cancel.clone();
    let _app_slot = tokio::select! {
        biased;
        () = wait_cancelled(&mut wait_cancel) => return Err(InvokeError::Cancelled),
        res = timeout_at(effective_deadline, app_sem.acquire_owned()) => match res {
            Ok(Ok(permit)) => permit,
            Ok(Err(e)) => return Err(failed(e.to_string())),
            Err(_) => return Err(InvokeError::DeadlineExceeded),
        },
    };
    let _slot = tokio::select! {
        biased;
        () = wait_cancelled(&mut wait_cancel) => return Err(InvokeError::Cancelled),
        res = timeout_at(effective_deadline, state.apps.guard_slots.clone().acquire_owned()) => match res {
            Ok(Ok(permit)) => permit,
            Ok(Err(e)) => return Err(failed(e.to_string())),
            Err(_) => return Err(InvokeError::DeadlineExceeded),
        },
    };
    let (blobs, sha) = (state.blobs.clone(), app.sha256.clone());
    let backend = match timeout_at(
        effective_deadline,
        state.apps.backend_if_epoch(app_id, &app.sha256, epoch, move || blobs.read_blocking(&sha).ok().flatten()),
    )
    .await
    {
        Ok(Ok(b)) => b,
        Ok(Err(e)) => {
            return Err(if state.apps.probe_app_epoch(app_id) != epoch {
                InvokeError::Cancelled
            } else {
                failed(e.to_string())
            });
        }
        Err(_) => return Err(InvokeError::DeadlineExceeded),
    };
    if state.apps.revoked(app_id).is_some() {
        return Ok(json!({ "tag": "allow" }));
    }
    if state.apps.stopped(app_id).is_some() {
        return Err(InvokeError::Trap("app stopped".into()));
    }
    if state.apps.probe_app_epoch(app_id) != epoch {
        return Err(InvokeError::Cancelled);
    }
    let remaining = effective_deadline.saturating_duration_since(Instant::now());
    if remaining.is_zero() {
        return Err(InvokeError::DeadlineExceeded);
    }
    let grant = Grant {
        state: state.clone(),
        app: app_id.to_string(),
        user: 0,
        permissions: app.permissions,
        exec_allow: app.exec_allow,
        http_allow: app.http_allow,
        settings: app.settings,
        first_party: app.first_party,
        // The agent itself, over no link.
        reach: Ok(()),
    };
    let res = backend.guard(params, &current_def, remaining, Ctx::for_hook(grant, epoch), cancel).await;
    if matches!(res, Err(InvokeError::App(AppError::Cancelled)))
        && state.apps.probe_app_epoch(app_id) != epoch
    {
        return Err(InvokeError::Cancelled);
    }
    res
}

/// What is about to be done to the web app [id].
pub fn stack(id: &str, action: &str) -> GuardedAction {
    GuardedAction::Stack(TargetAction { target: id.into(), action: action.into() })
}

/// The apps that object, for an audit row: never what they said.
pub fn ids(objections: &[Objection]) -> String {
    objections.iter().map(|o| o.id.as_str()).collect::<Vec<_>>().join(", ")
}

/// `409 {"error":"guarded","objections":[…]}`.
pub fn refused(objections: &[Objection]) -> HttpResponse {
    HttpResponse::Conflict().json(&json!({ "error": "guarded", "objections": objections }))
}
