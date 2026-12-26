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
        Ok(json!({
            "command": self.id,
            "serverId": call.server_id,
            "target": call.target,
            "args": Value::Object(args).to_string(),
        }))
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
            json!({ "contexts": ["server"], "shortcut": "Shift+Mod+K" }),
            json!({ "contexts": ["server"], "shortcut": "Mod+Shift+k" }),
            json!({ "contexts": ["server"], "shortcut": "Mod+Shift+F5" }),
        ] {
            assert!(one(bad.clone()).is_err(), "{bad}");
        }
        assert!(validate_commands(&[def(json!({})), def(json!({}))]).is_err());
    }
}
