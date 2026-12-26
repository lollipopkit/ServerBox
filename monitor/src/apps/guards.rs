//! Installed apps asked before something is done to this machine
//! (`sbm:app/guards`), for the panel or an MCP client. What a command line does,
//! Agent mode's included, is not asked about.

use std::sync::Arc;

use ntex::web::HttpResponse;
use sbm_app_runtime::guards::{GuardDef, GuardKind, GuardedAction, Objection, TargetAction, ask_all};
use sbm_app_runtime::package::Manifest;
use sbm_app_runtime::runtime::InvokeError;
use serde_json::{Value, json};

use crate::api::app_backend::approved;
use crate::api::server::AppState;
use crate::apps::hooks::LOCAL;
use crate::apps::runtime::{Ctx, Grant};

/// An app that guards something.
struct Guard {
    app_id: String,
    title: String,
    def: GuardDef,
}

/// Whether the apps that guard [action] let it be done; else those that object.
pub async fn check(state: &Arc<AppState>, action: &GuardedAction) -> Result<(), Vec<Objection>> {
    let guards = guards(state, action.kind()).await.map_err(|e| {
        tracing::error!("guards: {e}");
        vec![Objection { id: "serverbox.monitor".into(), title: "ServerBox Monitor".into(), reason: None }]
    })?;
    let params = Arc::new(action.params(LOCAL));
    let calls = guards
        .into_iter()
        .map(|guard| {
            let call = ask(state.clone(), guard.app_id.clone(), guard.def.clone(), params.clone());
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
            guard.def.objection(&guard.app_id, &guard.title, answer)
        })
        .collect();
    if objections.is_empty() { Ok(()) } else { Err(objections) }
}

/// The approved apps that guard actions of [kind], by id.
async fn guards(state: &AppState, kind: GuardKind) -> Result<Vec<Guard>, sqlx::Error> {
    let rows: Vec<(String, String)> = sqlx::query_as(
        "SELECT app_id, manifest FROM desk_app_package \
         WHERE approved_permissions IS NOT NULL AND json_extract(manifest, '$.guards') IS NOT NULL ORDER BY app_id",
    )
    .fetch_all(&state.db)
    .await?;
    let guards = rows.into_iter().filter(|(app_id, _)| !state.apps.halted(app_id)).filter_map(|(app_id, manifest)| {
        let manifest: Manifest = serde_json::from_str(&manifest).ok()?;
        let title = manifest.title_for("en");
        let def = manifest.guards.filter(|g| g.actions.contains(&kind))?;
        Some(Guard { app_id, title, def })
    });
    Ok(guards.collect())
}

async fn ask(state: Arc<AppState>, app_id: String, def: GuardDef, params: Arc<Value>) -> Result<Value, InvokeError> {
    let failed = |e: String| InvokeError::Trap(e);
    // Before the package is read: a replacement meanwhile ends the call.
    let epoch = state.apps.probe_app_epoch(&app_id);
    let cancel = state.apps.background_cancel_rx(&app_id);
    let app = approved(&state, &app_id)
        .await
        .map_err(|e| failed(e.to_string()))?
        .ok_or_else(|| failed("the app is no longer there".into()))?;
    let (blobs, sha) = (state.blobs.clone(), app.sha256.clone());
    let backend = state
        .apps
        .backend(&app.sha256, move || blobs.read_blocking(&sha).ok().flatten())
        .await
        .map_err(|e| failed(e.to_string()))?;
    let _slot = state.apps.guard_slots.acquire().await.map_err(|e| failed(e.to_string()))?;
    let grant = Grant {
        state: state.clone(),
        app: app_id,
        user: 0,
        permissions: app.permissions,
        exec_allow: app.exec_allow,
        http_allow: app.http_allow,
        settings: app.settings,
        first_party: app.first_party,
        // The agent itself, over no link.
        reach: Ok(()),
    };
    backend.guard(&params, &def, Ctx::for_hook(grant, epoch), cancel).await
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
