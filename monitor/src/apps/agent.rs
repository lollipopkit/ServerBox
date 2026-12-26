//! Installed apps' commands as an agent's tools: those their manifests call fit
//! for one (`agent`) and the owner allowed (`desk_app_package.agent_commands`),
//! in Agent mode and to MCP clients.

use std::sync::Arc;

use sbm_app_runtime::commands::{CommandDef, params_of, tool_name};
use sbm_app_runtime::package::Manifest;
use serde_json::Value;

use crate::api::app_backend::{Approved, approved};
use crate::api::server::AppState;
use crate::apps::runtime::{Ctx, Failure, Grant, Kind, error_code};

/// A command an agent may run.
#[derive(Debug, Clone)]
pub struct AgentCommand {
    pub app_id: String,
    /// The app's title, in English.
    pub app: String,
    pub def: CommandDef,
    /// What the agent calls it by.
    pub tool: String,
}

impl AgentCommand {
    /// How a person reads it: `Notes · Clean up`.
    pub fn label(&self) -> String {
        format!("{} · {}", self.app, self.def.title_for("en"))
    }
}

/// Every command an agent may run now, by app.
pub async fn offered(state: &AppState) -> Vec<AgentCommand> {
    let rows: Result<Vec<(String, String, String)>, _> = sqlx::query_as(
        "SELECT app_id, manifest, agent_commands FROM desk_app_package \
         WHERE approved_permissions IS NOT NULL AND agent_commands IS NOT NULL ORDER BY app_id",
    )
    .fetch_all(&state.db)
    .await;
    let rows = rows.unwrap_or_else(|e| {
        tracing::warn!("apps' commands for agents: {e}");
        Vec::new()
    });
    let mut offered = Vec::new();
    for (app_id, manifest, allowed) in rows {
        if state.apps.halted(&app_id) {
            continue;
        }
        let (Ok(manifest), Ok(allowed)) =
            (serde_json::from_str::<Manifest>(&manifest), serde_json::from_str::<Vec<String>>(&allowed))
        else {
            tracing::warn!(app = %app_id, "commands for agents: unreadable");
            continue;
        };
        let app = manifest.title_for("en");
        let fit = manifest.commands.into_iter().filter(|c| c.agent && allowed.contains(&c.id));
        offered.extend(fit.map(|def| AgentCommand { tool: tool_name(&app_id, &def.id), app_id: app_id.clone(), app: app.clone(), def }));
    }
    offered
}

/// Runs [command] with an agent's [arguments]: what it answers, or why it did
/// not run, for the agent to read. With the app's permissions and no password
/// for sudo.
pub async fn run(state: &Arc<AppState>, command: &AgentCommand, arguments: &Value) -> Result<Option<String>, String> {
    let call = command.def.tool_call(Some("local".into()), arguments)?;
    let params = params_of(std::slice::from_ref(&command.def), &call).map_err(|e| e.explain())?;
    let Ok(_slot) = state.apps.calls.clone().try_acquire_owned() else {
        return Err("too many calls to apps are running; try again".into());
    };
    let gone = || "the app is no longer there".to_string();
    // Before the package is read: a replacement meanwhile ends the call.
    let epoch = state.apps.probe_app_epoch(&command.app_id);
    // Asked again: what was allowed when the tools were listed may not be now.
    if !offered(state).await.iter().any(|c| c.app_id == command.app_id && c.def == command.def) {
        return Err(gone());
    }
    let Approved { sha256, permissions, exec_allow, http_allow, settings, first_party } =
        approved(state, &command.app_id).await.map_err(|e| e.to_string())?.ok_or_else(gone)?;
    let (blobs, sha) = (state.blobs.clone(), sha256.clone());
    let backend = state.apps.backend(&sha256, move || blobs.read_blocking(&sha).ok().flatten()).await.map_err(|e| e.to_string())?;
    let grant = Grant {
        state: state.clone(),
        app: command.app_id.clone(),
        user: 0,
        permissions,
        exec_allow,
        http_allow,
        settings,
        first_party,
        // The agent's transport was asked about before it got here.
        reach: Ok(()),
    };
    match backend.invoke(Kind::Command, "run", &params, Ctx::for_agent(grant, epoch)).await {
        Ok(text) => Ok(text.as_str().map(str::to_string)),
        Err(Failure::App(e)) => Err(match error_code(&e) {
            ("permissionDenied", what) if what == "sudo" => {
                "it needs root, and an agent has no password for sudo; the person can run it from the desk".into()
            }
            (code, message) if message.is_empty() => code.to_string(),
            (code, message) => format!("{code}: {message}"),
        }),
        Err(other) => Err(format!("the app failed: {other:?}")),
    }
}
