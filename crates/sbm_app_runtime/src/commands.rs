//! Commands a plugin declares (`commands` in `manifest.json`): the host shows
//! them where they apply, asks for their arguments and runs them through
//! `sbm:app/commands`.

use std::collections::{BTreeMap, BTreeSet};

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

use crate::package::{localized_text, valid_localized};
use crate::settings::{SettingDef, SettingError, validate_settings};

const MAX_COMMANDS: usize = 32;
const MAX_ARGS: usize = 8;

/// Where a command is offered, and what it is then run on.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum CommandContext {
    /// The App or the panel itself.
    Global,
    /// One server.
    Server,
    /// A file or folder of a server.
    File,
    Container,
    Process,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CommandDef {
    pub id: String,
    /// Plain text, or texts by locale.
    pub title: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<Value>,
    /// A Material Symbols name, as the manifest's `glyph`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
    pub contexts: Vec<CommandContext>,
    /// Asked about before it runs.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub destructive: bool,
    /// What the host asks for first, as a settings form does.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub args: Vec<SettingDef>,
    /// Keys that run it, on a `global` or `server` command: `Mod+Shift+K`,
    /// `Mod` being Command on Apple's keyboards and Control on the rest.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub shortcut: Option<String>,
    /// Fit for an agent (Agent mode, an MCP client), which has it as a tool
    /// once the user allows it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub agent: bool,
}

/// What a command is run on.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "tag", content = "val", rename_all = "camelCase")]
pub enum CommandTarget {
    Global,
    Server,
    File { path: String, directory: bool },
    Container { id: String, name: String },
    Process { pid: u32, name: String },
}

impl CommandTarget {
    pub fn context(&self) -> CommandContext {
        match self {
            Self::Global => CommandContext::Global,
            Self::Server => CommandContext::Server,
            Self::File { .. } => CommandContext::File,
            Self::Container { .. } => CommandContext::Container,
            Self::Process { .. } => CommandContext::Process,
        }
    }
}

/// One run of a command, as it was asked for.
#[derive(Debug, Clone, PartialEq)]
pub struct CommandCall {
    pub command: String,
    pub server_id: Option<String>,
    pub target: CommandTarget,
    /// By key; one left out is at its default.
    pub args: Map<String, Value>,
}

/// Why a command was not run.
#[derive(Debug, Clone, PartialEq, thiserror::Error)]
pub enum CommandError {
    #[error("no such command")]
    Unknown,
    #[error("the command does not apply here")]
    WrongContext,
    #[error("invalid target: {0}")]
    InvalidTarget(String),
    /// By argument; none for one the command does not take.
    #[error("invalid arguments")]
    Arguments(BTreeMap<String, Option<SettingError>>),
}

impl CommandDef {
    pub fn title_for(&self, locale: &str) -> String {
        localized_text(&self.title, locale).unwrap_or_else(|| self.id.clone())
    }

    pub fn description_for(&self, locale: &str) -> Option<String> {
        self.description.as_ref().and_then(|d| localized_text(d, locale))
    }

    /// The same with its texts in [locale].
    pub fn localized(mut self, locale: &str) -> Self {
        self.title = self.title_for(locale).into();
        self.description = self.description_for(locale).map(Value::from);
        self.args = self.args.into_iter().map(|arg| arg.localized(locale)).collect();
        self
    }

    fn validate(&self) -> Result<(), String> {
        let id = self.id.as_bytes();
        let valid_id = id.first().is_some_and(u8::is_ascii_lowercase)
            && id.len() <= 32
            && id.iter().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || *b == b'_');
        if !valid_id {
            return Err(format!("invalid id `{}`", self.id));
        }
        let at = |what: &str| Err(format!("`{}`: {what}", self.id));
        if !valid_localized(&self.title, 64) {
            return at("invalid title");
        }
        if self.description.as_ref().is_some_and(|d| !valid_localized(d, 300)) {
            return at("invalid description");
        }
        let valid_icon = |i: &String| {
            (1..=64).contains(&i.len()) && i.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
        };
        if !self.icon.as_ref().is_none_or(valid_icon) {
            return at("invalid icon");
        }
        let distinct: BTreeSet<_> = self.contexts.iter().map(|c| *c as u8).collect();
        if self.contexts.is_empty() || distinct.len() != self.contexts.len() {
            return at("invalid contexts");
        }
        if self.args.len() > MAX_ARGS {
            return at("too many args");
        }
        validate_settings(&self.args).map_err(|e| format!("`{}`: args: {e}", self.id))?;
        // An agent is never asked for a secret: it would be in its context.
        if self.agent && self.args.iter().any(SettingDef::is_secret) {
            return at("a secret argument on an `agent` command");
        }
        if let Some(shortcut) = &self.shortcut {
            let anywhere = self.contexts.iter().any(|c| matches!(c, CommandContext::Global | CommandContext::Server));
            if !anywhere || !valid_shortcut(shortcut) {
                return at("invalid shortcut");
            }
        }
        Ok(())
    }

    /// The parameters of `sbm:app/commands.run` for [call].
    pub fn params(&self, call: &CommandCall) -> Result<Value, CommandError> {
        if !self.contexts.contains(&call.target.context()) {
            return Err(CommandError::WrongContext);
        }
        call.target.validate().map_err(CommandError::InvalidTarget)?;
        let mut refused = BTreeMap::new();
        for key in call.args.keys().filter(|key| !self.args.iter().any(|d| d.key == **key)) {
            refused.insert(key.clone(), None);
        }
        let mut args = Map::new();
        for def in &self.args {
            match def.check(call.args.get(&def.key).unwrap_or(&Value::Null)) {
                Ok(value) => {
                    if let Some(value) = value.or_else(|| def.default_value()) {
                        args.insert(def.key.clone(), json!(value));
                    }
                }
                Err(e) => {
                    refused.insert(def.key.clone(), Some(e));
                }
            }
        }
        if !refused.is_empty() {
            return Err(CommandError::Arguments(refused));
        }
        let server_id = match call.target {
            CommandTarget::Global => None,
            _ => call.server_id.as_deref().filter(|s| !s.is_empty()),
        };
        Ok(json!({
            "command": self.id,
            "serverId": server_id,
            "target": call.target,
            "args": Value::Object(args).to_string(),
        }))
    }
}

impl CommandTarget {
    /// Validates target fields for both HTTP and Agent command entrypoints.
    pub fn validate(&self) -> Result<(), String> {
        match self {
            Self::Global | Self::Server => Ok(()),
            Self::File { path, .. } => {
                if valid_target_path(path) {
                    Ok(())
                } else {
                    Err("target.path must be a valid absolute path".into())
                }
            }
            Self::Container { id, name } => {
                if !valid_target_id(id) {
                    Err("target.id must be a valid container id or name".into())
                } else if !name.is_empty() && !valid_target_id(name) {
                    Err("target.name must be a valid container name".into())
                } else {
                    Ok(())
                }
            }
            Self::Process { pid, name } => {
                if *pid < 1 {
                    Err("target.pid must be a positive integer".into())
                } else if name.len() > 256 || name.chars().any(char::is_control) {
                    Err("target.name must not contain control characters".into())
                } else {
                    Ok(())
                }
            }
        }
    }
}

/// The name an agent calls [command] of plugin [plugin_id] by: at most 64 of the
/// letters every model API takes, `__` keeping `a.b_c` and `a_b.c` apart.
/// Any identifier containing `__` or exceeding 64 bytes is tagged with a BLAKE3
/// digest of the unambiguous `(plugin_id, command)` pair so distinct plugins or
/// commands can never collide.
pub fn tool_name(plugin_id: &str, command: &str) -> String {
    let name = format!("app_{}__{command}", plugin_id.replace('.', "__"));
    if name.len() <= 64 && !plugin_id.contains("__") && !command.contains("__") {
        return name;
    }
    let mut hasher = blake3::Hasher::new();
    hasher.update(plugin_id.as_bytes());
    hasher.update(b"\0");
    hasher.update(command.as_bytes());
    let hash = hasher.finalize().to_hex();
    let prefix = if name.len() <= 55 { name.as_str() } else { &name[..55] };
    format!("{prefix}_{}", &hash[..8])
}

/// Whether [new] preserves [old]'s agent-consent contract: both allow agents
/// and none of the security-relevant fields (`id`, `title`, `description`,
/// `contexts`, `destructive`, `args`) changed.
pub fn same_agent_contract(old: &CommandDef, new: &CommandDef) -> bool {
    old.agent
        && new.agent
        && old.id == new.id
        && old.title == new.title
        && old.description == new.description
        && old.contexts == new.contexts
        && old.destructive == new.destructive
        && old.args == new.args
}

impl CommandDef {
    /// What an agent is told of it, [app] being the plugin's title.
    pub fn tool_description(&self, app: &str) -> String {
        let mut text = format!("{app}: {}", self.title_for("en"));
        if let Some(description) = self.description_for("en") {
            text.push_str(". ");
            text.push_str(&description);
        }
        if self.destructive {
            text.push_str(" (Loses something that cannot be got back.)");
        }
        text
    }

    /// The arguments [`CommandDef::tool_call`] reads.
    pub fn tool_schema(&self) -> Value {
        let mut properties = Map::new();
        let mut required = Vec::new();
        if !self.args.is_empty() {
            let needed: Vec<_> = self.args.iter().filter(|a| a.required && a.default_value().is_none()).map(|a| &a.key).collect();
            if !needed.is_empty() {
                required.push("args");
            }
            let args: Map<String, Value> = self.args.iter().map(|a| (a.key.clone(), a.schema())).collect();
            properties.insert("args".into(), json!({ "type": "object", "properties": args, "required": needed, "additionalProperties": false }));
        }
        let on: Vec<&str> = self
            .contexts
            .iter()
            .filter_map(|c| match c {
                CommandContext::Global | CommandContext::Server => None,
                CommandContext::File => Some("file"),
                CommandContext::Container => Some("container"),
                CommandContext::Process => Some("process"),
            })
            .collect();
        if !on.is_empty() {
            let mut target = Map::from_iter([("kind".into(), json!({ "type": "string", "enum": on }))]);
            if on.contains(&"file") {
                target.insert("path".into(), json!({ "type": "string", "description": "A file's or folder's absolute path." }));
                target.insert("directory".into(), json!({ "type": "boolean", "description": "Whether the path is a folder." }));
            }
            if on.contains(&"container") {
                target.insert("id".into(), json!({ "type": "string", "description": "A container's id or name." }));
            }
            if on.contains(&"process") {
                target.insert("pid".into(), json!({ "type": "integer", "minimum": 1 }));
            }
            if on.len() == self.contexts.len() {
                required.push("target");
            }
            properties.insert("target".into(), json!({ "type": "object", "properties": target, "required": ["kind"], "additionalProperties": false }));
        }
        json!({ "type": "object", "properties": properties, "required": required, "additionalProperties": false })
    }

    /// The call an agent's [arguments] ask for, on server [server_id]; Err says
    /// what is wrong with them.
    pub fn tool_call(&self, server_id: Option<String>, arguments: &Value) -> Result<CommandCall, String> {
        let server_id = server_id.filter(|s| !s.is_empty());
        let Some(obj) = arguments.as_object() else {
            return Err("arguments must be an object".into());
        };
        for key in obj.keys() {
            if key != "args" && key != "target" {
                return Err(format!("unknown argument `{key}` (pass command inputs under `args`)"));
            }
        }
        let target = match obj.get("target") {
            None | Some(Value::Null) if server_id.is_some() && self.contexts.contains(&CommandContext::Server) => {
                CommandTarget::Server
            }
            None | Some(Value::Null) if self.contexts.contains(&CommandContext::Global) => CommandTarget::Global,
            None | Some(Value::Null) if self.contexts.contains(&CommandContext::Server) => {
                return Err("server_id is required".into());
            }
            None | Some(Value::Null) => return Err("target is required".into()),
            Some(target) => {
                let Some(tobj) = target.as_object() else {
                    return Err("target must be an object".into());
                };
                if server_id.is_none() {
                    return Err("server_id is required for this target".into());
                }
                match tobj.get("kind").and_then(Value::as_str) {
                    Some("file") => {
                        for key in tobj.keys() {
                            if !matches!(key.as_str(), "kind" | "path" | "directory") {
                                return Err(format!("unknown target field `{key}`"));
                            }
                        }
                        let path = tobj
                            .get("path")
                            .and_then(Value::as_str)
                            .filter(|s| valid_target_path(s))
                            .map(str::to_string)
                            .ok_or_else(|| "target.path must be a valid absolute path".to_string())?;
                        let directory = match tobj.get("directory") {
                            None | Some(Value::Null) => false,
                            Some(Value::Bool(b)) => *b,
                            Some(_) => return Err("target.directory must be a boolean".into()),
                        };
                        CommandTarget::File { path, directory }
                    }
                    Some("container") => {
                        for key in tobj.keys() {
                            if !matches!(key.as_str(), "kind" | "id") {
                                return Err(format!("unknown target field `{key}`"));
                            }
                        }
                        let id = tobj
                            .get("id")
                            .and_then(Value::as_str)
                            .filter(|s| valid_target_id(s))
                            .map(str::to_string)
                            .ok_or_else(|| "target.id must be a valid container id or name".to_string())?;
                        CommandTarget::Container { name: id.clone(), id }
                    }
                    Some("process") => {
                        for key in tobj.keys() {
                            if !matches!(key.as_str(), "kind" | "pid") {
                                return Err(format!("unknown target field `{key}`"));
                            }
                        }
                        let pid = tobj
                            .get("pid")
                            .and_then(Value::as_u64)
                            .filter(|&p| p >= 1)
                            .and_then(|p| u32::try_from(p).ok())
                            .ok_or("target.pid must be a positive integer")?;
                        CommandTarget::Process { pid, name: String::new() }
                    }
                    _ => return Err("target.kind is not one this command takes".into()),
                }
            }
        };
        if !self.contexts.contains(&target.context()) {
            return Err("the command does not apply here".into());
        }
        let server_id = match target {
            CommandTarget::Global => None,
            _ => server_id,
        };
        let args = match obj.get("args") {
            None | Some(Value::Null) => Map::new(),
            Some(Value::Object(args)) => args.clone(),
            Some(_) => return Err("args is not an object".into()),
        };
        Ok(CommandCall { command: self.id.clone(), server_id, target, args })
    }
}

fn valid_target_path(path: &str) -> bool {
    if path.is_empty() || path.len() > 4096 || path.chars().any(char::is_control) {
        return false;
    }
    let bytes = path.as_bytes();
    bytes[0] == b'/'
        || (bytes.len() >= 3
            && bytes[0].is_ascii_alphabetic()
            && bytes[1] == b':'
            && matches!(bytes[2], b'\\' | b'/'))
        || path.starts_with(r"\\")
}

fn valid_target_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 256 && !id.starts_with('-') && !id.chars().any(char::is_control)
}

impl CommandError {
    /// For an agent, to put right.
    pub fn explain(&self) -> String {
        match self {
            Self::Arguments(refused) => refused
                .iter()
                .map(|(key, why)| match why {
                    Some(why) => format!("args.{key}: {why}"),
                    None => format!("args.{key}: no such argument"),
                })
                .collect::<Vec<_>>()
                .join("; "),
            other => other.to_string(),
        }
    }
}

/// `Mod+Shift+K`: `Mod`, then `Alt` or `Shift` or both, then a letter or digit.
/// With `Mod` alone it would take a key of the App, the browser or a terminal.
fn valid_shortcut(shortcut: &str) -> bool {
    let mut parts: Vec<&str> = shortcut.split('+').collect();
    let key = parts.pop().unwrap_or_default();
    let valid_key = key.len() == 1 && key.bytes().all(|b| b.is_ascii_uppercase() || b.is_ascii_digit());
    valid_key && matches!(parts[..], ["Mod", "Shift"] | ["Mod", "Alt"] | ["Mod", "Alt", "Shift"])
}

/// Validates a manifest's `commands`.
pub fn validate_commands(commands: &[CommandDef]) -> Result<(), String> {
    if commands.len() > MAX_COMMANDS {
        return Err("too many commands".into());
    }
    let mut seen = BTreeSet::new();
    for def in commands {
        def.validate().map_err(|e| format!("commands: {e}"))?;
        if !seen.insert(def.id.as_str()) {
            return Err(format!("commands: duplicate id `{}`", def.id));
        }
    }
    Ok(())
}

/// The parameters of [call] by the command of [defs] it names.
pub fn params_of(defs: &[CommandDef], call: &CommandCall) -> Result<Value, CommandError> {
    defs.iter().find(|d| d.id == call.command).ok_or(CommandError::Unknown)?.params(call)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn def(v: Value) -> CommandDef {
        let mut full = json!({ "id": "clean", "title": "Clean", "contexts": ["file"] });
        full.as_object_mut().unwrap().extend(v.as_object().unwrap().clone());
        serde_json::from_value(full).unwrap()
    }

    fn call(target: CommandTarget, args: Value) -> CommandCall {
        CommandCall { command: "clean".into(), server_id: Some("s".into()), target, args: args.as_object().unwrap().clone() }
    }

    #[test]
    fn a_command_is_run_on_what_it_is_for_with_all_its_arguments() {
        let clean = def(json!({ "args": [
            { "key": "days", "title": "Days", "type": "number", "default": 7, "min": 1 },
            { "key": "name", "title": "Name", "type": "string", "required": true },
            { "key": "note", "title": "Note", "type": "string" },
        ]}));
        let file = CommandTarget::File { path: "/a".into(), directory: true };
        assert_eq!(
            clean.params(&call(file.clone(), json!({ "name": "x" }))).unwrap(),
            json!({
                "command": "clean", "serverId": "s",
                "target": { "tag": "file", "val": { "path": "/a", "directory": true } },
                "args": r#"{"days":7.0,"name":"x"}"#,
            })
        );
        assert_eq!(clean.params(&call(CommandTarget::Server, json!({}))), Err(CommandError::WrongContext));
        assert_eq!(
            clean.params(&call(file, json!({ "days": 0, "other": 1 }))),
            Err(CommandError::Arguments(BTreeMap::from([
                ("days".into(), Some(SettingError::OutOfRange)),
                ("name".into(), Some(SettingError::Required)),
                ("other".into(), None),
            ])))
        );
        assert_eq!(params_of(&[], &call(CommandTarget::Server, json!({}))), Err(CommandError::Unknown));
        assert_eq!(json!(CommandTarget::Server), json!({ "tag": "server" }));
    }

    #[test]
    fn an_agent_has_a_command_as_a_tool() {
        assert_eq!(tool_name("acme.notes", "clean"), "app_acme__notes__clean");
        assert_ne!(tool_name("a_b.c", "d"), tool_name("a.b_c", "d"));
        // Double underscores in publisher/name/command never collide across plugins.
        assert_ne!(tool_name("a.b__c", "d"), tool_name("a__b.c", "d"));
        assert_ne!(tool_name("a.b__c", "d"), tool_name("a.b", "c__d"));
        assert_ne!(tool_name("a__b.c", "d"), tool_name("a.b", "c__d"));
        let long = |c: char| tool_name(&format!("{0}.{0}", c.to_string().repeat(24)), &"x".repeat(32));
        assert_eq!(long('a').len(), 64);
        assert_ne!(tool_name(&format!("{0}.{0}", "a".repeat(24)), &"x".repeat(31)), long('a'));

        let clean = def(json!({ "contexts": ["server", "file"], "args": [
            { "key": "days", "title": "Days", "type": "number", "integer": true, "default": 7, "min": 1 },
            { "key": "mode", "title": "Mode", "description": "How", "type": "select", "required": true,
              "options": [{ "value": "fast", "title": "Fast" }] },
        ]}));
        assert_eq!(
            clean.tool_schema(),
            json!({
                "type": "object", "additionalProperties": false, "required": ["args"],
                "properties": {
                    "args": {
                        "type": "object", "additionalProperties": false, "required": ["mode"],
                        "properties": {
                            "days": { "type": "integer", "minimum": 1, "default": 7, "description": "Days" },
                            "mode": { "type": "string", "enum": ["fast"], "description": "Mode. How" },
                        },
                    },
                    "target": {
                        "type": "object", "additionalProperties": false, "required": ["kind"],
                        "properties": {
                            "kind": { "type": "string", "enum": ["file"] },
                            "path": { "type": "string", "description": "A file's or folder's absolute path." },
                            "directory": { "type": "boolean", "description": "Whether the path is a folder." },
                        },
                    },
                },
            })
        );
        let on = |arguments: Value| clean.tool_call(Some("s".into()), &arguments).map(|c| c.target);
        assert_eq!(on(json!({})), Ok(CommandTarget::Server));
        assert_eq!(
            on(json!({ "target": { "kind": "file", "path": "/a" } })),
            Ok(CommandTarget::File { path: "/a".into(), directory: false })
        );
        for bad in [
            json!("not an object"),
            json!({ "days": 1 }),
            json!({ "target": { "kind": "file" } }),
            json!({ "target": { "kind": "file", "path": "relative/path" } }),
            json!({ "target": { "kind": "file", "path": "/a\nb" } }),
            json!({ "target": { "kind": "file", "path": "/a", "directory": "yes" } }),
            json!({ "target": { "kind": "file", "path": "/a", "extra": 1 } }),
            json!({ "target": { "kind": "container", "id": "--rm" } }),
            json!({ "target": { "kind": "process", "pid": 0 } }),
            json!({ "target": { "kind": "vm" } }),
            json!({ "args": 1 }),
        ] {
            assert!(on(bad.clone()).is_err(), "{bad}");
        }
        let only_file = def(json!({}));
        assert!(only_file.tool_call(Some("s".into()), &json!({})).is_err());
        assert!(only_file.tool_call(None, &json!({ "target": { "kind": "file", "path": "/a" } })).is_err());
        assert_eq!(only_file.tool_schema()["required"], json!(["target"]));
        assert_eq!(
            def(json!({ "contexts": ["server"] })).tool_call(None, &json!({})).unwrap_err(),
            "server_id is required"
        );
        assert_eq!(
            def(json!({ "contexts": ["server"] }))
                .tool_call(Some("s".into()), &json!({ "target": { "kind": "container", "id": "c" } }))
                .unwrap_err(),
            "the command does not apply here"
        );
        let global_or_file = def(json!({ "contexts": ["global", "file"] }));
        let global_call = global_or_file.tool_call(Some("s".into()), &json!({})).unwrap();
        assert_eq!(global_call.target, CommandTarget::Global);
        assert_eq!(global_call.server_id, None);

        let refused = clean.params(
            &clean
                .tool_call(Some("s".into()), &json!({ "target": { "kind": "file", "path": "/a" }, "args": { "x": 1 } }))
                .unwrap(),
        );
        assert_eq!(refused.unwrap_err().explain(), "args.mode: a value is required; args.x: no such argument");
    }

    #[test]
    fn a_declaration_that_makes_no_sense_is_refused() {
        let one = |v: Value| validate_commands(&[def(v)]);
        assert_eq!(one(json!({})), Ok(()));
        assert_eq!(one(json!({ "contexts": ["server"], "shortcut": "Mod+Shift+K" })), Ok(()));
        assert_eq!(one(json!({ "contexts": ["global"], "shortcut": "Mod+Alt+Shift+9" })), Ok(()));
        for bad in [
            json!({ "id": "Clean" }),
            json!({ "title": "" }),
            json!({ "icon": "Broom" }),
            json!({ "contexts": [] }),
            json!({ "contexts": ["file", "file"] }),
            json!({ "args": [{ "key": "a", "title": "A", "type": "number", "min": 2, "max": 1 }] }),
            // A file is not chosen by a key.
            json!({ "shortcut": "Mod+Shift+K" }),
            json!({ "contexts": ["server"], "shortcut": "Mod+C" }),
            json!({ "agent": true, "args": [{ "key": "a", "title": "A", "type": "secret" }] }),
            json!({ "contexts": ["server"], "shortcut": "Shift+Mod+K" }),
            json!({ "contexts": ["server"], "shortcut": "Mod+Shift+k" }),
            json!({ "contexts": ["server"], "shortcut": "Mod+Shift+F5" }),
        ] {
            assert!(one(bad.clone()).is_err(), "{bad}");
        }
        assert!(validate_commands(&[def(json!({})), def(json!({}))]).is_err());
    }
}
