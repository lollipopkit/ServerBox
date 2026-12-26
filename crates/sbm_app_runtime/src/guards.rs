//! What a plugin is asked about before the host does it (`guards` in
//! `manifest.json`, answered by `sbm:app/guards`): it may refuse, and says why.

use std::collections::BTreeSet;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::task::JoinSet;

use sbm_parser::container::ContainerAction;
pub use sbm_parser::guard::{Objection, explain};

use crate::runtime::InvokeError;

/// The permission a plugin needs to be asked.
pub const GUARD_PERMISSION: &str = "guard";

const MIN_TIMEOUT_MS: u32 = 100;
const MAX_TIMEOUT_MS: u32 = 10_000;
const MAX_REASON_CHARS: usize = 300;

/// The actions a guard may ask to be told of beforehand.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum GuardKind {
    Container,
    Power,
    FileDelete,
    Stack,
}

/// What a guard that does not answer means for the action.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum OnFailure {
    #[default]
    Allow,
    Deny,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GuardDef {
    pub actions: Vec<GuardKind>,
    /// How long the action waits for the answer.
    #[serde(default = "default_timeout_ms")]
    pub timeout_ms: u32,
    /// When it traps, fails or runs out of time.
    #[serde(default)]
    pub on_failure: OnFailure,
}

const fn default_timeout_ms() -> u32 {
    3_000
}

impl GuardDef {
    pub fn timeout(&self) -> Duration {
        Duration::from_millis(self.timeout_ms.into())
    }

    /// Checks what a manifest with [permissions] declares.
    pub fn validate(&self, permissions: &[String]) -> Result<(), String> {
        let distinct: BTreeSet<_> = self.actions.iter().collect();
        if self.actions.is_empty() || distinct.len() != self.actions.len() {
            return Err("guards: invalid actions".into());
        }
        if !(MIN_TIMEOUT_MS..=MAX_TIMEOUT_MS).contains(&self.timeout_ms) {
            return Err(format!("guards: timeoutMs is not between {MIN_TIMEOUT_MS} and {MAX_TIMEOUT_MS}"));
        }
        if !permissions.iter().any(|p| p == GUARD_PERMISSION) {
            return Err(format!("guards need the `{GUARD_PERMISSION}` permission"));
        }
        Ok(())
    }

    /// Why the plugin objects to what it was asked about, which ended in
    /// [outcome]; none when it lets it be done.
    pub fn objection(&self, id: &str, title: &str, outcome: Result<Value, InvokeError>) -> Option<Objection> {
        let reason = match outcome {
            Ok(verdict) if verdict["tag"] == "allow" => return None,
            Ok(verdict) => Some(verdict["val"].as_str().map(printable).unwrap_or_default()),
            Err(_) => match self.on_failure {
                OnFailure::Allow => return None,
                OnFailure::Deny => None,
            },
        };
        Some(Objection { id: id.into(), title: title.into(), reason })
    }
}

/// Runs [calls] all at once; each one's answer with its key, in their order. One
/// that panicked is a trap, never missing.
pub async fn ask_all<K, F>(calls: Vec<(K, F)>) -> Vec<(K, Result<Value, InvokeError>)>
where
    F: Future<Output = Result<Value, InvokeError>> + Send + 'static,
{
    let mut asked = JoinSet::new();
    let mut answers = Vec::with_capacity(calls.len());
    for (i, (key, call)) in calls.into_iter().enumerate() {
        answers.push((key, Err(InvokeError::Trap("panicked".into()))));
        asked.spawn(async move { (i, call.await) });
    }
    while let Some(joined) = asked.join_next().await {
        if let Ok((i, answer)) = joined {
            answers[i].1 = answer;
        }
    }
    answers
}

/// [text] as one short line.
fn printable(text: &str) -> String {
    let line: String = text.chars().map(|c| if c.is_control() { ' ' } else { c }).take(MAX_REASON_CHARS).collect();
    line.trim().to_string()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum PowerAction {
    Shutdown,
    Reboot,
    Suspend,
}

/// What is done to a container or a web app.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TargetAction {
    pub target: String,
    pub action: String,
}

/// What is about to be done.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "tag", content = "val", rename_all = "camelCase")]
pub enum GuardedAction {
    Container(TargetAction),
    Power(PowerAction),
    /// The paths deleted, a folder with what is in it.
    FileDelete(Vec<String>),
    Stack(TargetAction),
}

impl From<&ContainerAction> for GuardedAction {
    fn from(action: &ContainerAction) -> Self {
        Self::Container(TargetAction { target: action.target().into(), action: action.name().into() })
    }
}

impl GuardedAction {
    pub fn kind(&self) -> GuardKind {
        match self {
            Self::Container(_) => GuardKind::Container,
            Self::Power(_) => GuardKind::Power,
            Self::FileDelete(_) => GuardKind::FileDelete,
            Self::Stack(_) => GuardKind::Stack,
        }
    }

    /// The parameters of `sbm:app/guards.check`, for one on [server_id].
    pub fn params(&self, server_id: &str) -> Value {
        json!({ "serverId": server_id, "action": self })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::AppError;

    fn def(value: Value) -> GuardDef {
        serde_json::from_value(value).unwrap()
    }

    #[test]
    fn a_guard_is_declared_with_its_permission_and_within_bounds() {
        let guard = ["guard".to_string()];
        let least = def(json!({ "actions": ["file-delete", "power"] }));
        assert_eq!((least.timeout_ms, least.on_failure), (3_000, OnFailure::Allow));
        assert_eq!(least.validate(&guard), Ok(()));
        assert!(least.validate(&["events".into()]).unwrap_err().contains("`guard`"));
        for wrong in [
            json!({ "actions": [] }),
            json!({ "actions": ["power", "power"] }),
            json!({ "actions": ["power"], "timeoutMs": 99 }),
            json!({ "actions": ["power"], "timeoutMs": 10_001 }),
        ] {
            assert!(def(wrong.clone()).validate(&guard).is_err(), "{wrong}");
        }
        assert!(serde_json::from_value::<GuardDef>(json!({ "actions": ["exec"] })).is_err());
        assert!(serde_json::from_value::<GuardDef>(json!({ "actions": ["power"], "onFailure": "ask" })).is_err());
    }

    #[test]
    fn an_action_is_told_as_the_contract_names_it() {
        let told = |action: GuardedAction| action.params("s")["action"].clone();
        let target = TargetAction { target: "web".into(), action: "stop".into() };
        assert_eq!(told(GuardedAction::Container(target)), json!({ "tag": "container", "val": { "target": "web", "action": "stop" } }));
        assert_eq!(told(GuardedAction::Power(PowerAction::Reboot)), json!({ "tag": "power", "val": "reboot" }));
        assert_eq!(told(GuardedAction::FileDelete(vec!["/a".into()])), json!({ "tag": "fileDelete", "val": ["/a"] }));
    }

    #[tokio::test]
    async fn a_call_that_panics_is_answered_for() {
        let call = |n: u8| async move {
            assert_ne!(n, 1);
            Ok(json!(n))
        };
        let answers = ask_all((0..3).map(|n| (n, call(n))).collect()).await;
        assert_eq!(answers.iter().map(|(n, answer)| (*n, answer.is_ok())).collect::<Vec<_>>(), [(0, true), (1, false), (2, true)]);
    }

    #[test]
    fn a_refusal_is_one_line_and_silence_is_what_the_manifest_says() {
        let open = def(json!({ "actions": ["power"] }));
        let closed = def(json!({ "actions": ["power"], "onFailure": "deny" }));
        let said = |def: &GuardDef, outcome| def.objection("a.b", "B", outcome).map(|o| o.to_string());

        assert_eq!(said(&closed, Ok(json!({ "tag": "allow" }))), None);
        let deny = |text: &str| Ok(json!({ "tag": "deny", "val": text }));
        assert_eq!(said(&open, deny("not\nnow ")).as_deref(), Some("refused by B: not now"));
        assert_eq!(said(&open, deny("")).as_deref(), Some("refused by B"));
        assert_eq!(open.objection("a.b", "B", deny(&"é".repeat(400))).unwrap().reason.unwrap().chars().count(), 300);

        for failure in [
            || InvokeError::DeadlineExceeded,
            || InvokeError::Trap("x".into()),
            || InvokeError::Cancelled,
            || InvokeError::App(AppError::Internal("x".into())),
        ] {
            assert_eq!(said(&open, Err(failure())), None);
            assert_eq!(said(&closed, Err(failure())).as_deref(), Some("refused: B did not answer"));
        }
    }
}
