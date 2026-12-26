//! Installed apps' commands the owner allows an agent (`apps::agent`), as tools
//! of a task: each through its permission mode, as any other program's tool.

use std::sync::Arc;

use fl_pi_llm::host::{BoxFuture, Cancel, Tool, ToolCall, ToolDef, ToolResult};
use serde_json::json;

use super::mcp::{allowed, shown_args};
use super::permissions::Effect;
use super::Flow;
use crate::api::server::AppState;
use crate::apps::agent::{self, AgentCommand};

/// What [flow] may call of the installed apps.
pub(super) async fn tools(state: &Arc<AppState>, flow: &Arc<Flow>) -> Vec<Arc<dyn Tool>> {
    let offered = agent::offered(state).await;
    offered.into_iter().map(|command| Arc::new(AppCommand { state: state.clone(), flow: flow.clone(), command }) as Arc<dyn Tool>).collect()
}

struct AppCommand {
    state: Arc<AppState>,
    flow: Arc<Flow>,
    command: AgentCommand,
}

impl Tool for AppCommand {
    fn def(&self) -> ToolDef {
        ToolDef {
            name: self.command.tool.clone(),
            label: Some(self.command.label()),
            description: self.command.def.tool_description(&self.command.app),
            parameters: self.command.def.tool_schema(),
            sequential: true,
        }
    }

    fn execute(&self, call: ToolCall, _cancel: Cancel) -> BoxFuture<'_, Result<ToolResult, String>> {
        Box::pin(async move {
            super::tools::may_run(&self.state, &self.flow).await?;
            let hub = &self.state.agent;
            let title = self.command.label();
            hub.step_begin(&self.flow, &call.id, &title, "system");
            hub.persist(&self.flow).await;
            let effect = if self.command.def.destructive { Effect::Danger } else { Effect::Change };
            let shown = format!("{title} {}", shown_args(&call));
            let r = match allowed(&self.state, &self.flow, &call, &title, shown, effect).await {
                Ok(true) => {
                    // Asked and answered: the account and the transport rule are checked again, now.
                    super::tools::may_run(&self.state, &self.flow).await?;
                    super::tools::record(
                        &self.state,
                        &format!("app {} command {}", self.command.app_id, self.command.def.id),
                        crate::api::ws::audit::Outcome::Ok,
                    )
                    .await;
                    agent::run(&self.state, &self.command, &call.args).await.map(|text| ToolResult::text(text.unwrap_or_else(|| "Done.".into())))
                }
                Ok(false) => Ok(ToolResult::text("The person declined. Nothing was run; change nothing else for this step.")
                    .with_details(json!({ "declined": true }))),
                Err(e) => Err(e),
            };
            hub.step_state(
                &self.flow,
                &call.id,
                match &r {
                    Ok(r) if r.details["declined"] == true => "cancelled",
                    Ok(_) => "done",
                    Err(_) => "failed",
                },
            );
            r
        })
    }
}
