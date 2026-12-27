//! [`crate::catalog::shell`]'s tools, answered on one [`Machine`].

use cmd_rules::Shell;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};

use super::containers::{self, ContainerPart};
use super::{Audit, Machine, Run, Stage, tmux};
use crate::access::{CommandPolicy, evaluate_layers};
use crate::{CallToolResult, structured, tool_error};
use sbm_parser::container::ContainerAction;

/// Answers [name] on [m]; `None` for a tool that is not one of
/// [`crate::catalog::shell`]'s, or is `run_command` (see [`run_command`]).
pub async fn call(m: &dyn Machine, name: &str, arguments: &Value) -> Option<CallToolResult> {
    Some(match name {
        "containers" => {
            let part: ContainerPart = match optional(arguments, "part") {
                Ok(part) => part.unwrap_or_default(),
                Err(e) => return Some(tool_error(format!("invalid part: {e}"))),
            };
            let id = arguments.get("id").and_then(Value::as_str);
            match containers::listing(m, part, id).await {
                Ok(response) => to_result(&response),
                Err(issue) => tool_error(format!("invalid container id: {} ({})", issue, issue.code())),
            }
        }
        "tmux" => structured(tmux::sessions(m).await),
        "container_action" => {
            const RUN_REFUSED: &str = "`container_action` does not support `run`; use `run_command` with the `exec` scope instead";
            // Both the flat tagged object (`{ "action": "stop", "id": "…" }`)
            // and a nested `{ "action": { "action": "stop", … } }` envelope.
            let raw = match arguments.get("action") {
                Some(inner) if inner.is_object() => inner,
                _ => arguments,
            };
            if raw.get("action").and_then(Value::as_str) == Some("run") {
                return Some(tool_error(RUN_REFUSED));
            }
            let action: ContainerAction = match serde_json::from_value(raw.clone()) {
                Ok(action) => action,
                Err(e) => return Some(tool_error(format!("invalid action: {e}"))),
            };
            // Creating/running arbitrary containers bypasses `exec` and command
            // policies via runtime flags; MCP callers must use `run_command`.
            if matches!(action, ContainerAction::Run { .. }) {
                return Some(tool_error(RUN_REFUSED));
            }
            match containers::apply(m, action).await {
                Ok(response) => structured(response),
                Err(issue) => tool_error(format!("refused: {} ({})", issue, issue.code())),
            }
        }
        _ => return None,
    })
}

/// `run_command`: [arguments]' command under every policy layer, no longer
/// than [max_bytes], as a command line of the account's own shell.
///
/// Recorded before it runs ([`Audit::Command`], [`command_summary`]): a
/// command that hangs or reboots the machine still has to be on file.
pub async fn run_command(
    m: &dyn Machine,
    arguments: &Value,
    layers: &[(&str, &CommandPolicy)],
    max_bytes: usize,
) -> CallToolResult {
    let Some(command) = arguments.get("command").and_then(Value::as_str) else {
        return tool_error("command is required");
    };
    if command.trim().is_empty() {
        return tool_error("command must not be empty");
    }
    if command.len() > max_bytes {
        return tool_error(format!("command exceeds the {max_bytes} byte limit"));
    }
    let shell = m.command_shell();
    if let Err(why) = evaluate_layers(command, shell, layers) {
        return tool_error(why);
    }
    m.record(Audit::Command { stage: Stage::Started, line: &command_summary_for(command, shell) }).await;
    match m.run(Run::Line(command), 0).await {
        Ok(out) => structured(json!({
            "exit_code": out.exit_code,
            "stdout": out.stdout,
            "stderr": out.stderr,
            "truncated": out.truncated,
            "timed_out": out.timed_out,
        })),
        Err(e) => {
            m.record(Audit::Command { stage: Stage::Failed, line: &e }).await;
            tool_error(format!("the command could not be run: {e}"))
        }
    }
}

/// What an audit row keeps of [cmd]: the programs it runs
/// ([`cmd_rules::programs`]), its size and the start of its BLAKE3 digest.
/// Never an argument or a value, which can be a secret; the digest tells
/// whether a command someone holds is the one that ran.
pub fn command_summary(cmd: &str) -> String {
    command_summary_for(cmd, Shell::Posix)
}

/// Like [`command_summary`], resolving program names according to [shell].
pub fn command_summary_for(cmd: &str, shell: Shell) -> String {
    const MAX_PROGRAMS: usize = 16;
    let programs = cmd_rules::programs_for(cmd, shell);
    let mut names = programs.iter().take(MAX_PROGRAMS).cloned().collect::<Vec<_>>().join(", ");
    if programs.len() > MAX_PROGRAMS {
        names.push_str(", …");
    }
    if names.is_empty() {
        names.push('-');
    }
    let digest = blake3::hash(cmd.as_bytes()).to_hex();
    format!("{names} ({} bytes, blake3 {})", cmd.len(), &digest[..16])
}

fn optional<T: DeserializeOwned>(arguments: &Value, key: &str) -> Result<Option<T>, serde_json::Error> {
    arguments.get(key).map(|v| serde_json::from_value(v.clone())).transpose()
}

fn to_result(value: &impl serde::Serialize) -> CallToolResult {
    structured(serde_json::to_value(value).unwrap_or(Value::Null))
}

#[cfg(test)]
mod tests {
    use super::super::fake::{Fake, ok};
    use super::*;
    use crate::access::CommandMode;
    use sbm_parser::SystemType;

    #[tokio::test]
    async fn a_command_is_held_to_every_layer_and_recorded_before_it_runs() {
        let m = Fake::new(SystemType::Linux, vec![("echo", ok("hi\n"))]);
        let open = CommandPolicy::default();
        let strict = CommandPolicy { mode: CommandMode::Allowlist, ..Default::default() };

        let refused = run_command(&m, &json!({ "command": "echo hi" }), &[("token", &strict)], 1024).await;
        assert_eq!(refused.is_error, Some(true));
        assert!(m.asked.lock().unwrap().is_empty());

        let ran = run_command(&m, &json!({ "command": "echo hi" }), &[("token", &open)], 1024).await;
        assert_eq!(ran.structured_content.unwrap()["stdout"], "hi\n");
        assert_eq!(m.audits.lock().unwrap().len(), 1);

        let long = run_command(&m, &json!({ "command": "echo hi" }), &[], 3).await;
        assert_eq!(long.is_error, Some(true));
    }

    /// An allowlist holds in the shell the machine has: what one reads as quoted
    /// is a command of its own in another.
    #[tokio::test]
    async fn an_allowlist_is_read_as_the_machines_shell_reads_the_command() {
        let policy = CommandPolicy { mode: CommandMode::Allowlist, allow: vec!["echo *".into()], deny: vec![] };
        let quoted = r#"echo "\" ; rd x #""#;
        for (system, command, runs) in [
            (SystemType::Linux, quoted, true),
            (SystemType::Windows, quoted, false),
            (SystemType::Windows, r#"echo "a b""#, true),
            (SystemType::Linux, "TZ=x\u{c}echo touch y", false),
            (SystemType::Bsd, "echo \\<<<EOF\necho '\nEOF\ntouch y\necho '", false),
        ] {
            let m = Fake::new(system, vec![("echo", ok(""))]);
            let answer = run_command(&m, &json!({ "command": command }), &[("token", &policy)], 1024).await;
            assert_eq!(answer.is_error != Some(true), runs, "{system:?}: {command}");
            assert_eq!(!m.asked.lock().unwrap().is_empty(), runs, "{system:?}: {command}");
        }
    }

    #[test]
    fn a_command_is_recorded_by_its_programs_never_its_arguments() {
        let script = "set -e\nMYSQL_PWD=hunter2 mysql -u root -phunter2 db < dump.sql";
        let summary = command_summary(script);
        assert!(summary.starts_with("set, mysql ("), "{summary}");
        assert!(!summary.contains("hunter2") && !summary.contains("root"), "{summary}");
        assert!(summary.contains(&format!("{} bytes", script.len())));
        assert_eq!(command_summary("   "), format!("- (3 bytes, blake3 {})", &blake3::hash(b"   ").to_hex()[..16]));
    }

    #[tokio::test]
    async fn a_tool_that_is_not_the_shells_is_not_answered() {
        let m = Fake::new(SystemType::Linux, vec![]);
        assert!(call(&m, "fs_read", &json!({})).await.is_none());
        assert!(call(&m, "run_command", &json!({})).await.is_none());
        assert!(call(&m, "kill_process", &json!({ "pid": 1 })).await.is_none());
    }

    #[tokio::test]
    async fn container_action_refuses_run_for_flat_and_nested_payloads() {
        let m = Fake::new(SystemType::Linux, vec![]);
        for args in [
            json!({ "action": "run" }),
            json!({ "action": "run", "image": "alpine:3" }),
            json!({ "action": "run", "image": "alpine:3", "name": "x", "args": "-p 8080:80" }),
            json!({ "action": { "action": "run", "image": "alpine:3", "args": "--rm" } }),
        ] {
            let res = call(&m, "container_action", &args).await.unwrap();
            assert_eq!(res.is_error, Some(true), "{args}");
            let text = res
                .content
                .iter()
                .filter_map(|c| c.as_text().map(|t| t.text.as_str()))
                .collect::<Vec<_>>()
                .join("\n");
            assert!(text.contains("run_command"), "{text}");
        }
        for args in [
            json!({ "action": "RUN", "image": "alpine:3" }),
            json!({ "action": { "action": { "action": "run", "image": "alpine:3" } } }),
        ] {
            let res = call(&m, "container_action", &args).await.unwrap();
            assert_eq!(res.is_error, Some(true), "{args}");
        }
        assert!(m.asked.lock().unwrap().is_empty());
    }
}
