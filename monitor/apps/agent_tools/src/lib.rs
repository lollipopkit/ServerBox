//! AI agents' backend (`sbm_parser::agents`), all as the agent's account:
//! what is installed read by the probe; install, update and removal run as
//! the app's job; a tool pointed at one of Agent mode's providers by its own
//! files, merged with what is there and written 0600 by a script reading
//! them on its standard input, so the provider's key is in no command line,
//! log or audit.

wit_bindgen::generate!({ path: ["../../wit", "../../wit-monitor", "wit"], world: "serverbox:agent-tools/agent-tools", generate_all });

use exports::serverbox::agent_tools::api::{self, Found, GatewayAction, GatewayOutput, Provider};
use exports::serverbox::agent_tools::jobs;
use sbm::app::types::Error;
use sbm::app::{host, job, shell};
use sbm::monitor::agent;
use sbm_parser::agents::{self as model, Api, ConfigureError};
use serverbox::agent_tools::types::Tool;

struct App;

fn of(tool: Tool) -> model::Tool {
    match tool {
        Tool::Codex => model::Tool::Codex,
        Tool::Claude => model::Tool::ClaudeCode,
        Tool::Pi => model::Tool::Pi,
        Tool::Opencode => model::Tool::Opencode,
        Tool::Hermes => model::Tool::Hermes,
        Tool::Openclaw => model::Tool::Openclaw,
    }
}

fn back(tool: model::Tool) -> Tool {
    match tool {
        model::Tool::Codex => Tool::Codex,
        model::Tool::ClaudeCode => Tool::Claude,
        model::Tool::Pi => Tool::Pi,
        model::Tool::Opencode => Tool::Opencode,
        model::Tool::Hermes => Tool::Hermes,
        model::Tool::Openclaw => Tool::Openclaw,
    }
}

fn api_id(api: Api) -> String {
    serde_json::to_value(api).ok().and_then(|v| v.as_str().map(str::to_string)).unwrap_or_default()
}

const MAX_ERROR_OUTPUT_BYTES: usize = 1024;

fn format_command_error(stdout: &[u8], stderr: &[u8], secret: &str) -> String {
    let out = text(stdout);
    let err = text(stderr);
    let sep = if !out.is_empty() && !err.is_empty() && !out.ends_with('\n') { "\n" } else { "" };
    let mut combined = format!("commandFailed\n{out}{sep}{err}");
    if !secret.is_empty() {
        combined = combined.replace(secret, "[REDACTED]");
        if let Ok(json_escaped) = serde_json::to_string(secret)
            && json_escaped.len() >= 2
        {
            let inner = &json_escaped[1..json_escaped.len() - 1];
            if inner != secret {
                combined = combined.replace(inner, "[REDACTED]");
            }
        }
        let pct_upper = url_percent_encode(secret, true);
        if pct_upper != secret {
            combined = combined.replace(&pct_upper, "[REDACTED]");
        }
        let pct_lower = url_percent_encode(secret, false);
        if pct_lower != secret && pct_lower != pct_upper {
            combined = combined.replace(&pct_lower, "[REDACTED]");
        }
    }
    let trimmed = combined.trim();
    if trimmed.len() <= MAX_ERROR_OUTPUT_BYTES {
        trimmed.to_string()
    } else {
        let mut end = MAX_ERROR_OUTPUT_BYTES;
        while !trimmed.is_char_boundary(end) {
            end -= 1;
        }
        format!("{}…", &trimmed[..end])
    }
}

fn url_percent_encode(s: &str, uppercase: bool) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else if uppercase {
            out.push_str(&format!("%{b:02X}"));
        } else {
            out.push_str(&format!("%{b:02x}"));
        }
    }
    out
}

fn text(b: &[u8]) -> String {
    String::from_utf8_lossy(b).into_owned()
}

/// [script] as the job's step: its lines in the job's log, failing on a
/// non-zero exit.
fn step(script: &str) -> Result<(), Error> {
    match job::run(script)? {
        0 => Ok(()),
        n => Err(Error::Internal(format!("exited with {n}"))),
    }
}

impl api::Guest for App {
    fn view() -> Result<Vec<Found>, Error> {
        let out = shell::exec(&model::probe_command(), None)?;
        Ok(model::parse_probe(&text(&out.stdout))
            .into_iter()
            .map(|f| Found {
                tool: back(f.tool),
                path: f.path,
                version: f.version,
                pinned: f.tool.pinned_label().map(str::to_string),
                homepage: f.tool.homepage().into(),
                gateway: f.tool.has_gateway(),
                apis: f.tool.apis().iter().copied().map(api_id).collect(),
            })
            .collect())
    }

    fn providers() -> Result<Vec<Provider>, Error> {
        Ok(agent::providers()?
            .into_iter()
            .map(|p| Provider { id: p.id, name: p.name, api: p.api, base_url: p.base_url, models: p.models })
            .collect())
    }

    fn configure(tool: Tool, provider: String, model_id: String) -> Result<(), Error> {
        let tool = of(tool);
        let endpoint = agent::endpoint(&provider)?.ok_or_else(|| Error::NotFound("unknownProvider".into()))?;
        let api = Api::from_id(&endpoint.api).ok_or_else(|| Error::InvalidArgument("wrongApi".into()))?;
        let target = model::Target { base_url: endpoint.base_url, api, key: endpoint.key.unwrap_or_default(), model: model_id };
        let mut existing = Vec::new();
        for rel in model::config_files(tool) {
            let out = shell::exec(&model::read_file_command(rel), None)?;
            existing.push((out.status == 0).then(|| text(&out.stdout)));
        }
        let (writes, commands) = model::configure(tool, &target, &existing).map_err(|e| match e {
            ConfigureError::WrongApi => Error::InvalidArgument("wrongApi".into()),
            ConfigureError::Invalid => Error::InvalidArgument("invalid".into()),
            ConfigureError::Unreadable { path } => Error::FailedPrecondition(format!("unreadable\n{path}")),
        })?;
        for w in &writes {
            let out = shell::exec(&model::write_private_script(w.path), Some(w.content.as_bytes()))?;
            if out.status != 0 {
                return Err(Error::Internal(format!("writeFailed\n{}", w.path)));
            }
        }
        // OpenClaw's configuration changes only with its gateway stopped:
        // stopped first when it runs, started again after.
        let gateway_ran = tool == model::Tool::Openclaw && shell::exec(model::OPENCLAW_STATUS, None).is_ok_and(|o| model::openclaw_gateway_running(&text(&o.stdout)));
        if gateway_ran
            && let Some(stop) = model::gateway_script(tool, model::GatewayAction::Stop)
            && !shell::exec(&stop, None).is_ok_and(|o| o.status == 0)
        {
            return Err(Error::FailedPrecondition("gatewayWouldNotStop".into()));
        }
        let restart = || {
            if gateway_ran && let Some(start) = model::gateway_script(tool, model::GatewayAction::Start) {
                let _ = shell::exec(&start, None);
            }
        };
        for cmd in &commands {
            match shell::exec(cmd, None) {
                Ok(o) if o.status == 0 => {}
                Ok(o) => {
                    restart();
                    return Err(Error::Unavailable(format_command_error(&o.stdout, &o.stderr, &target.key)));
                }
                Err(e) => {
                    restart();
                    return Err(e);
                }
            }
        }
        restart();
        host::log(host::Level::Info, &format!("{} uses {provider}/{}", tool.id(), target.model));
        Ok(())
    }

    fn gateway(tool: Tool, action: GatewayAction) -> Result<GatewayOutput, Error> {
        let action = match action {
            GatewayAction::Status => model::GatewayAction::Status,
            GatewayAction::Install => model::GatewayAction::Install,
            GatewayAction::Start => model::GatewayAction::Start,
            GatewayAction::Stop => model::GatewayAction::Stop,
        };
        let script = model::gateway_script(of(tool), action).ok_or_else(|| Error::NotFound("noGateway".into()))?;
        let out = shell::exec(&script, None)?;
        Ok(GatewayOutput { exit_code: out.status, output: text(&out.stdout) })
    }
}

impl jobs::Guest for App {
    fn install(tool: Tool) -> Result<(), Error> {
        step(&model::install_script(of(tool)))
    }

    fn update(tool: Tool) -> Result<(), Error> {
        step(&model::update_script(of(tool)))
    }

    fn uninstall(tool: Tool, purge: bool) -> Result<(), Error> {
        step(&model::uninstall_script(of(tool), purge))
    }
}

export!(App);
