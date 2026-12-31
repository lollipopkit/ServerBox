//! `/apps/{id}/settings`: the form an app's manifest declares, drawn by the
//! panel and kept here (`apps::settings`).

use std::collections::BTreeMap;
use std::sync::Arc;

use ntex::web::{self, HttpRequest, HttpResponse};
use sbm_app_runtime::hooks::HookEvent;
use sbm_app_runtime::settings::SettingError;
use serde::Deserialize;
use serde_json::{Map, Value, json};

use super::WebError;
use super::admin::audit;
use super::apps::tell_own;
use super::authz;
use super::desk::DeskEvent;
use super::json::{Json, Max};
use super::server::AppState;
use super::ws::audit::Action;
use crate::apps::settings::{self, SaveError};

/// Every setting of an app at its longest, as JSON escapes it at its worst.
const MAX_BODY: usize = 1 << 20;

fn not_found() -> HttpResponse {
    HttpResponse::NotFound().json(&json!({ "error": "notFound" }))
}

/// `GET /apps/{id}/settings`: each setting as declared, with its `value` (null
/// for a secret) and whether it is `set`.
pub async fn get(req: HttpRequest, id: web::types::Path<String>, state: Arc<AppState>) -> Result<HttpResponse, WebError> {
    require!(authz::acting_caller(&req, &state).await);
    form(&state, &id).await
}

async fn form(state: &AppState, id: &str) -> Result<HttpResponse, WebError> {
    let defs = match settings::declared_by(&state.db, id).await {
        Ok(Some(defs)) => defs,
        Ok(None) => return Ok(not_found()),
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    match settings::form(&state.db, &state.sealer, id, defs).await {
        Ok(fields) => Ok(HttpResponse::Ok().json(&json!({ "settings": fields }))),
        Err(e) => Ok(super::respond::internal(&e)),
    }
}

/// What is wrong with each value, `unknown` for one nothing declares.
pub(super) fn problems(refused: BTreeMap<String, Option<SettingError>>) -> Map<String, Value> {
    refused.into_iter().map(|(key, e)| (key, e.map_or_else(|| json!("unknown"), |e| json!(e)))).collect()
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Values {
    values: Map<String, Value>,
    #[serde(default)]
    expected_secret_keys: Option<Vec<String>>,
}

/// `PUT /apps/{id}/settings`: keeps the values given, all or none, and answers
/// the form (`settings::save` says what null means). `422 invalidSettings` names
/// what is wrong with each, and `409 superseded` rejects saving a key whose
/// secret classification was downgraded by a concurrent update.
pub async fn put(
    req: HttpRequest,
    id: web::types::Path<String>,
    body: Json<Values, Max<MAX_BODY>>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    require!(authz::acting_caller(&req, &state).await);
    if state.apps.revoked(&id).is_some() {
        return Ok(HttpResponse::Forbidden().json(&json!({ "error": "appRevoked" })));
    }
    // Before the write transaction: a version put in its place meanwhile has
    // settings of its own to declare, and is not told of these.
    let epoch = state.apps.probe_app_epoch(&id);
    let body = body.into_inner();
    let changed = match settings::save_installed(
        &state.db,
        &state.sealer,
        &id,
        body.values,
        body.expected_secret_keys.as_deref(),
    )
    .await
    {
        Ok(changed) => changed,
        Err(SaveError::NotFound) => return Ok(not_found()),
        Err(SaveError::Superseded) => {
            return Ok(HttpResponse::Conflict().json(&json!({ "error": "superseded" })));
        }
        Err(SaveError::Refused(problems)) => {
            return Ok(HttpResponse::UnprocessableEntity()
                .json(&json!({ "error": "invalidSettings", "problems": self::problems(problems) })));
        }
        Err(e) => return Ok(super::respond::internal(&e)),
    };
    if !changed.is_empty() {
        // The names of what changed, never what to.
        audit(&req, &state, Action::Write, format!("app settings {} {}", id.as_str(), changed.join(" "))).await;
        tell_own(&state, &id, HookEvent::SettingsChanged { keys: changed }, epoch);
        state.desk.send(DeskEvent::Apps);
    }
    form(&state, &id).await
}
