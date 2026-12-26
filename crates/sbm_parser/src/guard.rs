//! What keeps ServerBox from doing something that was asked for: an installed
//! plugin that answers for it (`sbm_app_runtime::guards`).

use serde::Serialize;

/// A plugin that does not let an action be done.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Objection {
    pub id: String,
    pub title: String,
    /// In the plugin's words, empty when it gave none; none when it did not
    /// answer and is set to refuse then.
    pub reason: Option<String>,
}

impl std::fmt::Display for Objection {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self.reason.as_deref() {
            Some("") => write!(f, "refused by {}", self.title),
            Some(reason) => write!(f, "refused by {}: {reason}", self.title),
            None => write!(f, "refused: {} did not answer", self.title),
        }
    }
}

/// [objections] as an agent reads them.
pub fn explain(objections: &[Objection]) -> String {
    objections.iter().map(Objection::to_string).collect::<Vec<_>>().join("; ")
}
