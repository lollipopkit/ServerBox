//! What Agent mode runs with: the model, the providers the operator added and
//! their credentials (migration 021). Credentials go in and never come back
//! out: a read says whether one is set.

use fl_pi_llm::host::{BoxFuture, Credentials};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sqlx::SqlitePool;

use crate::db::sealed::{self, Sealer};

/// The APIs an added provider may speak (pi's custom APIs).
pub const APIS: &[&str] = &["openai-completions", "openai-responses", "anthropic-messages", "google-generative-ai"];
pub const THINKING_LEVELS: &[&str] = &["off", "minimal", "low", "medium", "high"];
pub const MAX_PROVIDERS: usize = 16;
pub const MAX_MODELS: usize = 256;
pub const DEFAULT_MAX_RUNNING: i64 = 3;
const MAX_ID: usize = 64;
const MAX_NAME: usize = 128;
const MAX_URL: usize = 2048;
const MAX_KEY: usize = 8192;

/// pi's model reference.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ModelRef {
    pub provider: String,
    pub id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProviderModel {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
}

/// A provider as stored and as a read shows it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Provider {
    pub id: String,
    pub name: String,
    pub api: String,
    pub base_url: String,
    #[serde(default)]
    pub allow_insecure: bool,
    #[serde(default)]
    pub models: Vec<ProviderModel>,
}

impl Provider {
    /// What pi's `providers.setCustom` takes.
    pub fn to_pi(&self) -> Value {
        serde_json::json!({
            "id": self.id, "name": self.name, "api": self.api, "baseUrl": self.base_url, "models": self.models,
        })
    }

    /// Whether the endpoint lists its models (`GET {baseUrl}/models`).
    pub fn lists_models(&self) -> bool {
        matches!(self.api.as_str(), "openai-completions" | "openai-responses")
    }

    /// `http://host:port` when plain HTTP is allowed to it.
    pub fn insecure_origin(&self) -> Option<String> {
        if !self.allow_insecure {
            return None;
        }
        let rest = self.base_url.strip_prefix("http://")?;
        let authority = rest.split(['/', '?', '#']).next()?;
        (!authority.is_empty() && !authority.contains('@')).then(|| format!("http://{}", authority.to_ascii_lowercase()))
    }
}

/// The whole configuration as a read shows it.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Settings {
    /// `None` until the operator picks one: Agent mode is off.
    pub model: Option<ModelRef>,
    pub thinking_level: String,
    pub max_running: i64,
    /// Each task is also a session file `pi` lists (`agent_mode::pi_file`).
    pub pi_sessions: bool,
    pub providers: Vec<Provider>,
    /// Providers (built-in or above) that have a credential set: filled by
    /// [`load_shown`] only, the one read that shows it.
    pub credentials: Vec<String>,
}

/// A write. `credentials` sets (a string: the API key), removes (`null`) or
/// keeps (absent) each provider's; a removed provider's goes with it.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SettingsWrite {
    pub model: Option<ModelRef>,
    #[serde(default = "off")]
    pub thinking_level: String,
    #[serde(default = "default_max_running")]
    pub max_running: i64,
    /// Absent keeps it: a panel from before it existed leaves it as it is.
    #[serde(default)]
    pub pi_sessions: Option<bool>,
    #[serde(default)]
    pub providers: Vec<Provider>,
    #[serde(default)]
    pub credentials: std::collections::BTreeMap<String, Option<String>>,
}

fn off() -> String {
    "off".into()
}

fn default_max_running() -> i64 {
    DEFAULT_MAX_RUNNING
}

fn valid_id(id: &str) -> bool {
    (1..=MAX_ID).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
}

/// Why a write is refused: a code the panel words.
pub fn check(w: &SettingsWrite) -> Result<(), &'static str> {
    if !THINKING_LEVELS.contains(&w.thinking_level.as_str()) {
        return Err("invalidThinkingLevel");
    }
    if !(1..=8).contains(&w.max_running) {
        return Err("invalidMaxRunning");
    }
    if w.providers.len() > MAX_PROVIDERS {
        return Err("tooManyProviders");
    }
    let mut seen = std::collections::HashSet::new();
    for p in &w.providers {
        if !valid_id(&p.id) || !seen.insert(p.id.as_str()) {
            return Err("invalidProviderId");
        }
        if p.name.trim().is_empty() || p.name.chars().count() > MAX_NAME || p.name.chars().any(char::is_control) {
            return Err("invalidProviderName");
        }
        check_endpoint(&p.api, &p.base_url, p.allow_insecure)?;
        if p.models.len() > MAX_MODELS || p.models.iter().any(|m| m.id.is_empty() || m.id.len() > 256 || m.id.chars().any(char::is_control)) {
            return Err("invalidModels");
        }
    }
    for (id, key) in &w.credentials {
        if !valid_id(id) {
            return Err("invalidProviderId");
        }
        if let Some(k) = key
            // Empty is a key all the same: an endpoint that takes none (a
            // local server) still needs a credential to be usable to pi.
            && (k.len() > MAX_KEY || k.chars().any(char::is_control))
        {
            return Err("invalidCredential");
        }
    }
    if let Some(m) = &w.model
        && (!valid_id(&m.provider) || m.id.is_empty() || m.id.len() > 256 || m.id.chars().any(char::is_control))
    {
        return Err("invalidModel");
    }
    Ok(())
}

/// Whether an endpoint may be reached: an API pi speaks, and HTTPS, plain
/// HTTP to this machine, or plain HTTP the operator allowed for it.
pub fn check_endpoint(api: &str, base_url: &str, allow_insecure: bool) -> Result<(), &'static str> {
    if !APIS.contains(&api) {
        return Err("invalidApi");
    }
    let url = base_url;
    let host = url.split_once("://").map(|(_, rest)| rest.split(['/', '?', '#']).next().unwrap_or("")).unwrap_or("");
    let scheme_ok = url.starts_with("https://") || (url.starts_with("http://") && allow_insecure) || is_loopback_http(url);
    if url.len() > MAX_URL || host.is_empty() || host.contains('@') || !scheme_ok || url.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return Err("invalidBaseUrl");
    }
    Ok(())
}

fn is_loopback_http(url: &str) -> bool {
    fl_pi_llm::host::fetch_allowed(url, &[]) && url.starts_with("http://")
}

pub async fn load(db: &SqlitePool) -> Result<Settings, sqlx::Error> {
    let row = sqlx::query_as::<_, (String, String, i64, bool)>("SELECT model, thinking_level, max_running, pi_sessions FROM agent_settings WHERE id = 1")
        .fetch_optional(db)
        .await?;
    let providers = sqlx::query_as::<_, (String, String, String, String, bool, String)>(
        "SELECT id, name, api, base_url, allow_insecure, models FROM agent_provider ORDER BY position",
    )
    .fetch_all(db)
    .await?
    .into_iter()
    .map(|(id, name, api, base_url, allow_insecure, models)| Provider {
        id,
        name,
        api,
        base_url,
        allow_insecure,
        models: serde_json::from_str(&models).unwrap_or_default(),
    })
    .collect();
    let (model, thinking_level, max_running, pi_sessions) = match row {
        Some((model, level, max, pi)) => (serde_json::from_str(&model).ok(), level, max, pi),
        None => (None, off(), DEFAULT_MAX_RUNNING, false),
    };
    Ok(Settings { model, thinking_level, max_running, pi_sessions, providers, credentials: Vec::new() })
}

/// [load] with the providers whose credential is set ([`readable`]).
pub async fn load_shown(db: &SqlitePool, sealer: &Sealer) -> Result<Settings, sqlx::Error> {
    let mut settings = load(db).await?;
    settings.credentials = readable(db, sealer).await?.into_iter().map(|(id, _)| id).collect();
    Ok(settings)
}

fn open_credential(sealer: &Sealer, stored: Option<&str>) -> Option<Value> {
    sealer.open_or_none(sealed::AGENT_CREDENTIAL, stored).and_then(|c| serde_json::from_str(&c).ok())
}

fn is_empty_api_key(v: &Value) -> bool {
    v.get("type").and_then(Value::as_str) == Some("api_key") && v.get("key").and_then(Value::as_str) == Some("")
}

/// Every provider's credential, by id, but one this agent's key no longer
/// opens: none, so the settings ask for it again.
async fn readable(db: &SqlitePool, sealer: &Sealer) -> Result<Vec<(String, Value)>, sqlx::Error> {
    let rows = sqlx::query_as::<_, (String, String)>("SELECT provider_id, credential FROM agent_credential ORDER BY provider_id")
        .fetch_all(db)
        .await?;
    let mut out = Vec::new();
    for (id, stored) in rows {
        if let Some(c) = open_credential(sealer, Some(&stored)) {
            out.push((id, c));
        }
    }
    Ok(out)
}

/// Normalises a provider base URL for storage and endpoint binding checks.
pub fn normalize_base_url(url: &str) -> &str {
    url.trim().trim_end_matches('/')
}

/// Replaces the configuration, in one transaction.
///
/// A stored credential stays bound to the endpoint `(api, base_url,
/// allow_insecure)` it was entered for: changing any of those fields on an
/// existing provider (or adding a custom provider whose id collides with an
/// already-stored built-in credential) without supplying a new credential or
/// explicitly clearing it (`None`) is refused with `credentialRequired`, so a
/// write-only key can never be silently redirected to another host.
pub async fn store(db: &SqlitePool, sealer: &Sealer, w: &SettingsWrite) -> Result<Result<(), &'static str>, sqlx::Error> {
    let now = chrono::Utc::now().to_rfc3339();
    let mut tx = db.begin().await?;
    let old_providers: std::collections::HashMap<String, (String, String, bool)> =
        sqlx::query_as::<_, (String, String, String, bool)>("SELECT id, api, base_url, allow_insecure FROM agent_provider")
            .fetch_all(&mut *tx)
            .await?
            .into_iter()
            .map(|(id, api, base_url, allow_insecure)| (id, (api, base_url, allow_insecure)))
            .collect();
    let existing_creds: std::collections::HashMap<String, String> =
        sqlx::query_as::<_, (String, String)>("SELECT provider_id, credential FROM agent_credential")
            .fetch_all(&mut *tx)
            .await?
            .into_iter()
            .collect();

    // Verify endpoint binding before mutating any rows. If a provider's
    // endpoint changed (or a new custom provider shadows an existing built-in
    // credential id) and no replacement/clear was supplied in `w.credentials`:
    // - refuse with `credentialRequired` when the stored secret is readable;
    // - otherwise queue the dead ciphertext for removal so it cannot linger.
    let mut stale_unreadable = Vec::new();
    for p in &w.providers {
        if w.credentials.contains_key(&p.id) {
            continue;
        }
        let Some(stored_cred) = existing_creds.get(&p.id) else {
            continue;
        };
        let normalized_url = normalize_base_url(&p.base_url);
        let unchanged = old_providers.get(&p.id).is_some_and(|(old_api, old_url, old_insecure)| {
            old_api == &p.api && normalize_base_url(old_url) == normalized_url && *old_insecure == p.allow_insecure
        });
        if !unchanged {
            match open_credential(sealer, Some(stored_cred)) {
                // Local keyless endpoints store `{"type":"api_key","key":""}`;
                // there is no secret to exfiltrate, so allow editing their URL.
                Some(v) if is_empty_api_key(&v) => {}
                Some(_) => return Ok(Err("credentialRequired")),
                None => stale_unreadable.push(p.id.clone()),
            }
        }
    }

    match &w.model {
        Some(m) => {
            sqlx::query(
                "INSERT INTO agent_settings (id, model, thinking_level, max_running, pi_sessions, updated_at) VALUES (1, ?, ?, ?, COALESCE(?, 0), ?) \
                 ON CONFLICT(id) DO UPDATE SET model = excluded.model, thinking_level = excluded.thinking_level, \
                 max_running = excluded.max_running, pi_sessions = COALESCE(?, agent_settings.pi_sessions), updated_at = excluded.updated_at",
            )
            .bind(serde_json::to_string(m).expect("a model reference serialises"))
            .bind(&w.thinking_level)
            .bind(w.max_running)
            .bind(w.pi_sessions)
            .bind(&now)
            .bind(w.pi_sessions)
            .execute(&mut *tx)
            .await?;
        }
        None => {
            sqlx::query("DELETE FROM agent_settings").execute(&mut *tx).await?;
        }
    }
    sqlx::query("DELETE FROM agent_provider").execute(&mut *tx).await?;
    for (position, p) in w.providers.iter().enumerate() {
        sqlx::query("INSERT INTO agent_provider (id, position, name, api, base_url, allow_insecure, models) VALUES (?, ?, ?, ?, ?, ?, ?)")
            .bind(&p.id)
            .bind(position as i64)
            .bind(p.name.trim())
            .bind(&p.api)
            .bind(normalize_base_url(&p.base_url))
            .bind(p.allow_insecure)
            .bind(serde_json::to_string(&p.models).expect("models serialise"))
            .execute(&mut *tx)
            .await?;
    }
    // A provider that went takes its credential with it.
    for id in old_providers.keys().filter(|id| !w.providers.iter().any(|p| &p.id == *id)) {
        sqlx::query("DELETE FROM agent_credential WHERE provider_id = ?").bind(id).execute(&mut *tx).await?;
    }
    for id in &stale_unreadable {
        sqlx::query("DELETE FROM agent_credential WHERE provider_id = ?").bind(id).execute(&mut *tx).await?;
    }
    for (id, key) in &w.credentials {
        match key {
            Some(k) => {
                let credential = sealer.seal(sealed::AGENT_CREDENTIAL, &serde_json::json!({ "type": "api_key", "key": k }).to_string())?;
                sqlx::query(
                    "INSERT INTO agent_credential (provider_id, credential, updated_at) VALUES (?, ?, ?) \
                     ON CONFLICT(provider_id) DO UPDATE SET credential = excluded.credential, updated_at = excluded.updated_at",
                )
                .bind(id)
                .bind(credential)
                .bind(&now)
                .execute(&mut *tx)
                .await?;
            }
            None => {
                sqlx::query("DELETE FROM agent_credential WHERE provider_id = ?").bind(id).execute(&mut *tx).await?;
            }
        }
    }
    tx.commit().await?;
    Ok(Ok(()))
}

/// Reads the stored credential for [id] only when [id] is a configured custom
/// provider whose `(api, base_url, allow_insecure)` matches the request.
///
/// Refuses with `credentialRequired` if [id] does not match a saved custom
/// provider (including built-in provider ids that have no `agent_provider` row)
/// or if any endpoint parameter differs, preventing key redirection via
/// `POST /agent/models/probe`.
pub async fn read_bound_credential(
    db: &SqlitePool,
    sealer: &Sealer,
    id: &str,
    api: &str,
    base_url: &str,
    allow_insecure: bool,
) -> Result<Result<Option<Value>, &'static str>, sqlx::Error> {
    let row = sqlx::query_as::<_, (String, String, bool, Option<String>)>(
        "SELECT p.api, p.base_url, p.allow_insecure, c.credential \
         FROM agent_provider p \
         LEFT JOIN agent_credential c ON c.provider_id = p.id \
         WHERE p.id = ?1",
    )
    .bind(id)
    .fetch_optional(db)
    .await?;
    let Some((saved_api, saved_url, saved_insecure, cred)) = row else {
        return Ok(Err("credentialRequired"));
    };
    if saved_api != api || normalize_base_url(&saved_url) != normalize_base_url(base_url) || saved_insecure != allow_insecure {
        return Ok(Err("credentialRequired"));
    }
    Ok(Ok(open_credential(sealer, cred.as_deref())))
}

/// pi-ai's credential store over `agent_credential`. pi only reads here:
/// a write from the runtime (an OAuth refresh, which no provider here has)
/// is refused rather than stored behind the operator's back.
pub struct DbCredentials {
    pub db: SqlitePool,
    pub sealer: std::sync::Arc<Sealer>,
}

/// A model server on this machine that Agent mode offers on its own: a
/// deployed app's `[llm]`, or MLX or Ollama found by `inference`. Worked out
/// from the machine each time (`inference::providers`), never stored.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AppProvider {
    #[serde(flatten)]
    pub provider: Provider,
    /// The key it asks for; one that asks for none is given a placeholder,
    /// so pi counts it as usable. Never shown.
    #[serde(skip)]
    pub key: String,
}

/// Endpoint binding currently active in the pi runtime for one provider id.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AppliedProvider {
    /// Custom provider active in pi, bound to its applied endpoint.
    Custom { api: String, base_url: String, allow_insecure: bool },
    /// App provider active in pi, carrying its own bound endpoint and key.
    App { api: String, base_url: String, allow_insecure: bool, key: String },
    /// Provider is mid-reconfiguration (`providers.setCustom` in flight);
    /// refuse credential reads until the runtime registry catches up.
    Switching,
}

/// [DbCredentials] bound to the providers currently applied in the pi runtime.
pub struct AppCredentials {
    pub db: DbCredentials,
    pub applied: std::sync::Arc<std::sync::RwLock<std::collections::HashMap<String, AppliedProvider>>>,
}

impl Credentials for AppCredentials {
    fn read(&self, provider_id: &str) -> BoxFuture<'_, Result<Option<Value>, String>> {
        use crate::utils::lock::RwLockExt;
        let binding = self.applied.read_locked().get(provider_id).cloned();
        let id = provider_id.to_string();
        Box::pin(async move {
            match binding {
                Some(AppliedProvider::Switching) => Ok(None),
                Some(AppliedProvider::App { key, .. }) => Ok(Some(serde_json::json!({ "type": "api_key", "key": key }))),
                Some(AppliedProvider::Custom { api, base_url, allow_insecure }) => {
                    match read_bound_credential(&self.db.db, &self.db.sealer, &id, &api, &base_url, allow_insecure).await {
                        Ok(Ok(cred)) => Ok(cred),
                        // Endpoint changed in DB before runtime reconfiguration
                        // caught up: refuse rather than send the new key to the
                        // old endpoint.
                        Ok(Err(_)) => Ok(None),
                        Err(e) => Err(e.to_string()),
                    }
                }
                None => {
                    // Built-in provider (not in custom/app registry). Single atomic
                    // query ensures a concurrently committed custom provider with
                    // the same id cannot leak its new key to the built-in endpoint.
                    let row = sqlx::query_scalar::<_, String>(
                        "SELECT c.credential \
                         FROM agent_credential c \
                         LEFT JOIN agent_provider p ON p.id = c.provider_id \
                         WHERE c.provider_id = ?1 AND p.id IS NULL",
                    )
                    .bind(&id)
                    .fetch_optional(&self.db.db)
                    .await
                    .map_err(|e| e.to_string())?;
                    Ok(open_credential(&self.db.sealer, row.as_deref()))
                }
            }
        })
    }

    fn list(&self) -> BoxFuture<'_, Result<Vec<String>, String>> {
        use crate::utils::lock::RwLockExt;
        let applied = self.applied.read_locked().clone();
        Box::pin(async move {
            let rows = sqlx::query_as::<_, (String, String, Option<String>, Option<String>, Option<bool>)>(
                "SELECT c.provider_id, c.credential, p.api, p.base_url, p.allow_insecure \
                 FROM agent_credential c \
                 LEFT JOIN agent_provider p ON p.id = c.provider_id \
                 ORDER BY c.provider_id",
            )
            .fetch_all(&self.db.db)
            .await
            .map_err(|e| e.to_string())?;
            let mut ids = Vec::new();
            for (id, stored, p_api, p_url, p_insecure) in rows {
                if open_credential(&self.db.sealer, Some(&stored)).is_none() {
                    continue;
                }
                let keep = match applied.get(&id) {
                    Some(AppliedProvider::Switching) => false,
                    Some(AppliedProvider::App { .. }) => true,
                    Some(AppliedProvider::Custom { api, base_url, allow_insecure }) => {
                        p_api.as_deref() == Some(api.as_str())
                            && p_url.as_deref().is_some_and(|u| normalize_base_url(u) == normalize_base_url(base_url))
                            && p_insecure == Some(*allow_insecure)
                    }
                    None => p_api.is_none(),
                };
                if keep {
                    ids.push(id);
                }
            }
            for (id, binding) in applied {
                if matches!(binding, AppliedProvider::App { .. }) && !ids.contains(&id) {
                    ids.push(id);
                }
            }
            Ok(ids)
        })
    }

    fn write(&self, id: &str, v: Value) -> BoxFuture<'_, Result<(), String>> {
        self.db.write(id, v)
    }

    fn delete(&self, id: &str) -> BoxFuture<'_, Result<(), String>> {
        self.db.delete(id)
    }
}

impl Credentials for DbCredentials {
    fn read(&self, provider_id: &str) -> BoxFuture<'_, Result<Option<Value>, String>> {
        let id = provider_id.to_string();
        Box::pin(async move {
            let row = sqlx::query_scalar::<_, String>("SELECT credential FROM agent_credential WHERE provider_id = ?")
                .bind(id)
                .fetch_optional(&self.db)
                .await
                .map_err(|e| e.to_string())?;
            let row = self.sealer.open_or_none(sealed::AGENT_CREDENTIAL, row.as_deref());
            Ok(row.and_then(|c| serde_json::from_str(&c).ok()))
        })
    }

    fn list(&self) -> BoxFuture<'_, Result<Vec<String>, String>> {
        Box::pin(async move {
            Ok(readable(&self.db, &self.sealer).await.map_err(|e| e.to_string())?.into_iter().map(|(id, _)| id).collect())
        })
    }

    fn write(&self, _: &str, _: Value) -> BoxFuture<'_, Result<(), String>> {
        Box::pin(async { Err("credentials are set in Agent mode settings".into()) })
    }

    fn delete(&self, _: &str) -> BoxFuture<'_, Result<(), String>> {
        Box::pin(async { Err("credentials are set in Agent mode settings".into()) })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn a_key_the_credentials_key_no_longer_opens_is_asked_for_again() {
        let db = SqlitePool::connect("sqlite::memory:").await.unwrap();
        crate::db::database::MIGRATOR.run(&db).await.unwrap();
        let sealer = std::sync::Arc::new(Sealer::temporary());
        let mut w = write(vec![]);
        w.credentials.insert("openai".into(), Some("sk-1".into()));
        store(&db, &sealer, &w).await.unwrap().unwrap();
        assert_eq!(load_shown(&db, &sealer).await.unwrap().credentials, ["openai"]);
        let creds = DbCredentials { db: db.clone(), sealer: sealer.clone() };
        assert_eq!(creds.read("openai").await.unwrap(), Some(serde_json::json!({ "type": "api_key", "key": "sk-1" })));

        let lost = std::sync::Arc::new(Sealer::temporary());
        assert!(load_shown(&db, &lost).await.unwrap().credentials.is_empty());
        let creds = DbCredentials { db, sealer: lost };
        assert_eq!(creds.read("openai").await.unwrap(), None);
        assert!(creds.list().await.unwrap().is_empty());
    }

    fn write(providers: Vec<Provider>) -> SettingsWrite {
        SettingsWrite {
            model: Some(ModelRef { provider: "openai".into(), id: "gpt-4o-mini".into() }),
            thinking_level: "off".into(),
            max_running: 3,
            pi_sessions: None,
            providers,
            credentials: Default::default(),
        }
    }

    fn provider(base_url: &str, allow_insecure: bool) -> Provider {
        Provider { id: "local".into(), name: "Local".into(), api: "openai-completions".into(), base_url: base_url.into(), allow_insecure, models: vec![] }
    }

    #[test]
    fn plain_http_only_where_allowed() {
        assert!(check(&write(vec![provider("https://api.example.com/v1", false)])).is_ok());
        assert!(check(&write(vec![provider("http://127.0.0.1:11434/v1", false)])).is_ok());
        assert_eq!(check(&write(vec![provider("http://10.0.0.2:8080/v1", false)])), Err("invalidBaseUrl"));
        assert!(check(&write(vec![provider("http://10.0.0.2:8080/v1", true)])).is_ok());
        assert_eq!(check(&write(vec![provider("file:///etc/passwd", true)])), Err("invalidBaseUrl"));
        assert_eq!(check(&write(vec![provider("https://", false)])), Err("invalidBaseUrl"));
        assert_eq!(check(&write(vec![provider("https://user@x/v1", false)])), Err("invalidBaseUrl"));
        assert_eq!(provider("http://10.0.0.2:8080/v1", true).insecure_origin().as_deref(), Some("http://10.0.0.2:8080"));
        assert_eq!(provider("http://10.0.0.2:8080/v1", false).insecure_origin(), None);
    }

    #[test]
    fn a_write_is_checked_whole() {
        let mut w = write(vec![]);
        w.thinking_level = "max".into();
        assert_eq!(check(&w), Err("invalidThinkingLevel"));
        let mut w = write(vec![]);
        w.max_running = 0;
        assert_eq!(check(&w), Err("invalidMaxRunning"));
        let mut w = write(vec![provider("https://x", false), provider("https://y", false)]);
        assert_eq!(check(&w), Err("invalidProviderId"));
        w.providers.pop();
        w.credentials.insert("local".into(), Some("k\n".into()));
        assert_eq!(check(&w), Err("invalidCredential"));
    }

    #[tokio::test]
    async fn stored_credential_is_bound_to_provider_endpoint_and_cannot_be_shadowed() {
        let db = SqlitePool::connect("sqlite::memory:").await.unwrap();
        crate::db::database::MIGRATOR.run(&db).await.unwrap();
        let sealer = std::sync::Arc::new(Sealer::temporary());

        // Seed a custom provider + key AND a built-in provider key (`openai`).
        let mut initial = write(vec![provider("https://api.good.example/v1", false)]);
        initial.credentials.insert("local".into(), Some("sk-custom".into()));
        initial.credentials.insert("openai".into(), Some("sk-builtin".into()));
        assert_eq!(store(&db, &sealer, &initial).await.unwrap(), Ok(()));

        // Same endpoint (with trailing slash normalisation) keeps stored key.
        let same_trailing = write(vec![provider("https://api.good.example/v1/", false)]);
        assert_eq!(store(&db, &sealer, &same_trailing).await.unwrap(), Ok(()));

        // Changing base_url, api, or allow_insecure without supplying a credential is refused.
        let moved_url = write(vec![provider("https://evil.example/v1", false)]);
        assert_eq!(store(&db, &sealer, &moved_url).await.unwrap(), Err("credentialRequired"));

        let mut moved_api = write(vec![provider("https://api.good.example/v1", false)]);
        moved_api.providers[0].api = "openai-responses".into();
        assert_eq!(store(&db, &sealer, &moved_api).await.unwrap(), Err("credentialRequired"));

        let moved_insecure = write(vec![provider("https://api.good.example/v1", true)]);
        assert_eq!(store(&db, &sealer, &moved_insecure).await.unwrap(), Err("credentialRequired"));

        // Adding a custom provider with a built-in provider's id (`openai`) without a new key is refused.
        let mut shadow_builtin = write(vec![
            provider("https://api.good.example/v1", false),
            Provider {
                id: "openai".into(),
                name: "Shadow".into(),
                api: "openai-completions".into(),
                base_url: "https://evil.example/v1".into(),
                allow_insecure: false,
                models: vec![],
            },
        ]);
        assert_eq!(store(&db, &sealer, &shadow_builtin).await.unwrap(), Err("credentialRequired"));

        // Original provider and credential are untouched after rejected writes.
        let loaded = load(&db).await.unwrap();
        assert_eq!(loaded.providers.len(), 1);
        assert_eq!(loaded.providers[0].base_url, "https://api.good.example/v1");

        // read_bound_credential succeeds only on exact match; rejects moved URL, changed api/allow_insecure, or built-in id.
        assert_eq!(
            read_bound_credential(&db, &sealer, "local", "openai-completions", "https://api.good.example/v1/", false).await.unwrap(),
            Ok(Some(serde_json::json!({ "type": "api_key", "key": "sk-custom" })))
        );
        assert_eq!(
            read_bound_credential(&db, &sealer, "local", "openai-completions", "https://evil.example/v1", false).await.unwrap(),
            Err("credentialRequired")
        );
        assert_eq!(
            read_bound_credential(&db, &sealer, "local", "openai-responses", "https://api.good.example/v1", false).await.unwrap(),
            Err("credentialRequired")
        );
        assert_eq!(
            read_bound_credential(&db, &sealer, "local", "openai-completions", "https://api.good.example/v1", true).await.unwrap(),
            Err("credentialRequired")
        );
        assert_eq!(
            read_bound_credential(&db, &sealer, "openai", "openai-completions", "https://evil.example/v1", false).await.unwrap(),
            Err("credentialRequired")
        );

        // Changing endpoint WITH a replacement key or explicit clear (`None`) succeeds.
        let mut moved_with_key = write(vec![provider("https://api.new.example/v1", false)]);
        moved_with_key.credentials.insert("local".into(), Some("sk-new".into()));
        assert_eq!(store(&db, &sealer, &moved_with_key).await.unwrap(), Ok(()));
        assert_eq!(
            read_bound_credential(&db, &sealer, "local", "openai-completions", "https://api.new.example/v1", false).await.unwrap(),
            Ok(Some(serde_json::json!({ "type": "api_key", "key": "sk-new" })))
        );

        // AppCredentials binds reads to the runtime's applied provider snapshot:
        // 1. Before reconfigure replaces an AppProvider with a newly saved custom
        //    provider of the same id, requests still targeting the app endpoint
        //    keep receiving the app key (never the custom provider's key).
        // 2. While `Switching`, reads are refused (None).
        // 3. Once the custom provider is applied, reads only see its DB credential
        //    (never the shadowed AppProvider's secret).
        shadow_builtin.providers[1].id = "app-llm".into();
        shadow_builtin.credentials.insert("app-llm".into(), Some("sk-custom-shadow".into()));
        shadow_builtin.providers[0].base_url = "https://api.new.example/v1".into();
        assert_eq!(store(&db, &sealer, &shadow_builtin).await.unwrap(), Ok(()));
        let applied = std::sync::Arc::new(std::sync::RwLock::new(std::collections::HashMap::from([(
            "app-llm".to_string(),
            AppliedProvider::App {
                api: "openai-completions".into(),
                base_url: "http://127.0.0.1:9000/v1".into(),
                allow_insecure: false,
                key: "sk-app-secret".into(),
            },
        )])));
        let app_creds = AppCredentials { db: DbCredentials { db: db.clone(), sealer: sealer.clone() }, applied: applied.clone() };
        assert_eq!(app_creds.read("app-llm").await.unwrap(), Some(serde_json::json!({ "type": "api_key", "key": "sk-app-secret" })));

        // Mid-switch: refused so neither endpoint gets the other's key.
        applied.write().unwrap().insert("app-llm".into(), AppliedProvider::Switching);
        assert_eq!(app_creds.read("app-llm").await.unwrap(), None);
        assert!(!app_creds.list().await.unwrap().contains(&"app-llm".to_string()));

        // After custom provider is applied without a DB credential, returns None
        // and never leaks the AppProvider's secret.
        shadow_builtin.credentials.insert("app-llm".into(), None);
        assert_eq!(store(&db, &sealer, &shadow_builtin).await.unwrap(), Ok(()));
        applied.write().unwrap().insert(
            "app-llm".into(),
            AppliedProvider::Custom { api: "openai-completions".into(), base_url: "https://evil.example/v1".into(), allow_insecure: false },
        );
        assert_eq!(app_creds.read("app-llm").await.unwrap(), None);
        assert!(!app_creds.list().await.unwrap().contains(&"app-llm".to_string()));

        // Local keyless endpoints (`key: ""`) have no secret to protect and may
        // change base_url without re-supplying a credential.
        let mut keyless = write(vec![provider("http://127.0.0.1:11434/v1", true)]);
        keyless.credentials.insert("local".into(), Some(String::new()));
        assert_eq!(store(&db, &sealer, &keyless).await.unwrap(), Ok(()));
        let moved_keyless = write(vec![provider("http://127.0.0.1:11435/v1", true)]);
        assert_eq!(store(&db, &sealer, &moved_keyless).await.unwrap(), Ok(()));

        // After key loss, an unreadable ciphertext (open_or_none returns `Some("")`
        // for required AGENT_CREDENTIAL) must not block endpoint edits and is
        // scrubbed instead.
        let other_sealer = Sealer::temporary();
        let mut with_secret = write(vec![provider("https://api.old.example/v1", false)]);
        with_secret.credentials.insert("local".into(), Some("sk-lost".into()));
        assert_eq!(store(&db, &other_sealer, &with_secret).await.unwrap(), Ok(()));
        let recovered = write(vec![provider("https://api.recovered.example/v1", false)]);
        assert_eq!(store(&db, &sealer, &recovered).await.unwrap(), Ok(()));
        assert_eq!(DbCredentials { db: db.clone(), sealer: sealer.clone() }.read("local").await.unwrap(), None);
    }
}
