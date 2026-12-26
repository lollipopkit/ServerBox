//! What is set of each app's settings (`settings` in its manifest, checked by
//! `sbm_app_runtime::settings`): a value as JSON, a secret sealed and apart.

use std::collections::{BTreeMap, BTreeSet};

use sbm_app_runtime::runtime::AppError;
use sbm_app_runtime::settings::{SettingDef, SettingError, SettingValue};
use serde::Serialize;
use serde_json::{Map, Value};
use sqlx::{SqliteConnection, SqlitePool};

use crate::api::server::AppState;
use crate::db::sealed::{DESK_APP_SECRET, Sealer};

/// The settings a stored manifest declares.
pub fn declared(manifest: &str) -> Vec<SettingDef> {
    #[derive(serde::Deserialize)]
    struct Settings {
        #[serde(default)]
        settings: Vec<SettingDef>,
    }
    serde_json::from_str::<Settings>(manifest).map(|m| m.settings).unwrap_or_else(|e| {
        tracing::warn!("settings of a stored app manifest: {e}");
        Vec::new()
    })
}

/// [`declared`] of the installed [app_id]; none for one that is not installed.
pub async fn declared_by(db: &SqlitePool, app_id: &str) -> Result<Option<Vec<SettingDef>>, sqlx::Error> {
    let manifest: Option<String> =
        sqlx::query_scalar("SELECT manifest FROM desk_app_package WHERE app_id = ?").bind(app_id).fetch_optional(db).await?;
    Ok(manifest.as_deref().map(declared))
}

/// What [app_id]'s setting [key] is set to, for the app itself.
pub async fn read(state: &AppState, app_id: &str, key: &str, secret: bool) -> Result<Option<Value>, AppError> {
    let stored = if secret {
        "SELECT secret FROM desk_app_secret WHERE app_id = ? AND key = ?"
    } else {
        "SELECT value FROM desk_app_setting WHERE app_id = ? AND key = ?"
    };
    let unavailable = |e: &dyn std::fmt::Display| {
        tracing::warn!(app = %app_id, "setting {key}: {e}");
        AppError::Unavailable("settings".into())
    };
    let stored: Option<String> =
        sqlx::query_scalar(stored).bind(app_id).bind(key).fetch_optional(&state.db).await.map_err(|e| unavailable(&e))?;
    let Some(stored) = stored else { return Ok(None) };
    if secret {
        let clear = state.sealer.open(DESK_APP_SECRET, &stored).map_err(|e| unavailable(&e))?;
        return Ok(Some(Value::String(clear)));
    }
    serde_json::from_str(&stored).map(Some).map_err(|e| unavailable(&e))
}

/// One field of an app's settings form.
#[derive(Debug, Serialize)]
pub struct Field {
    #[serde(flatten)]
    pub def: SettingDef,
    /// What it is set to, else its default; null for a secret, whatever it is.
    pub value: Option<SettingValue>,
    /// Whether it was set: all there is to know of a secret.
    pub set: bool,
}

struct Stored {
    values: BTreeMap<String, Value>,
    secrets: BTreeSet<String>,
}

async fn stored(conn: &mut SqliteConnection, app_id: &str) -> Result<Stored, sqlx::Error> {
    let values: Vec<(String, String)> =
        sqlx::query_as("SELECT key, value FROM desk_app_setting WHERE app_id = ?").bind(app_id).fetch_all(&mut *conn).await?;
    let secrets: Vec<String> =
        sqlx::query_scalar("SELECT key FROM desk_app_secret WHERE app_id = ?").bind(app_id).fetch_all(&mut *conn).await?;
    Ok(Stored {
        values: values.into_iter().filter_map(|(k, v)| Some((k, serde_json::from_str(&v).ok()?))).collect(),
        secrets: secrets.into_iter().collect(),
    })
}

/// [defs], filled in with what [app_id] has set.
pub async fn form(db: &SqlitePool, app_id: &str, defs: Vec<SettingDef>) -> Result<Vec<Field>, sqlx::Error> {
    let stored = stored(&mut *db.acquire().await?, app_id).await?;
    Ok(defs
        .into_iter()
        .map(|def| {
            if def.is_secret() {
                return Field { value: None, set: stored.secrets.contains(&def.key), def };
            }
            let value = stored.values.get(&def.key);
            Field { value: def.effective(value), set: value.is_some(), def }
        })
        .collect())
}

/// Why nothing was kept.
#[derive(Debug, thiserror::Error)]
pub enum SaveError {
    /// By key; none for a key the app does not declare.
    #[error("{0:?}")]
    Refused(BTreeMap<String, Option<SettingError>>),
    #[error(transparent)]
    Sealed(#[from] crate::db::sealed::Error),
    #[error(transparent)]
    Db(#[from] sqlx::Error),
}

/// Keeps [values] as [app_id]'s settings, all of them or none; the keys that are
/// not what they were. A null takes one back to its default, but leaves a secret
/// as it is, which an empty text takes away. A setting not in [values] stays.
pub async fn save(
    db: &SqlitePool,
    sealer: &Sealer,
    app_id: &str,
    defs: &[SettingDef],
    values: Map<String, Value>,
) -> Result<Vec<String>, SaveError> {
    let mut tx = db.begin_with("BEGIN IMMEDIATE").await?;
    let stored = stored(&mut tx, app_id).await?;
    let mut refused = BTreeMap::new();
    let mut checked = Vec::new();
    for (key, value) in values {
        let Some(def) = defs.iter().find(|d| d.key == key) else {
            refused.insert(key, None);
            continue;
        };
        if def.is_secret() && value.is_null() && stored.secrets.contains(&key) {
            continue;
        }
        match def.check(&value) {
            Ok(value) => checked.push((def, value)),
            Err(e) => {
                refused.insert(key, Some(e));
            }
        }
    }
    if !refused.is_empty() {
        return Err(SaveError::Refused(refused));
    }
    let mut changed = Vec::new();
    for (def, value) in checked {
        let (table, column) = if def.is_secret() { ("desk_app_secret", "secret") } else { ("desk_app_setting", "value") };
        let Some(value) = value else {
            let gone = sqlx::query(sqlx::AssertSqlSafe(format!("DELETE FROM {table} WHERE app_id = ? AND key = ?")))
                .bind(app_id)
                .bind(&def.key)
                .execute(&mut *tx)
                .await?;
            if gone.rows_affected() > 0 {
                changed.push(def.key.clone());
            }
            continue;
        };
        let text = match value {
            SettingValue::Text(secret) if def.is_secret() => sealer.seal(DESK_APP_SECRET, &secret)?,
            value => {
                let json = serde_json::to_value(&value).unwrap_or(Value::Null);
                if stored.values.get(&def.key) == Some(&json) {
                    continue;
                }
                json.to_string()
            }
        };
        sqlx::query(sqlx::AssertSqlSafe(format!(
            "INSERT INTO {table} (app_id, key, {column}) VALUES (?, ?, ?) ON CONFLICT(app_id, key) DO UPDATE SET {column} = excluded.{column}"
        )))
        .bind(app_id)
        .bind(&def.key)
        .bind(text)
        .execute(&mut *tx)
        .await?;
        changed.push(def.key.clone());
    }
    tx.commit().await?;
    Ok(changed)
}

/// Forgets what is set for [app_id].
pub async fn forget(conn: &mut SqliteConnection, app_id: &str) -> Result<(), sqlx::Error> {
    sqlx::query("DELETE FROM desk_app_setting WHERE app_id = ?").bind(app_id).execute(&mut *conn).await?;
    sqlx::query("DELETE FROM desk_app_secret WHERE app_id = ?").bind(app_id).execute(&mut *conn).await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const APP: &str = "acme.notes";

    async fn db() -> SqlitePool {
        let db = sqlx::sqlite::SqlitePoolOptions::new().max_connections(1).connect("sqlite::memory:").await.unwrap();
        crate::db::database::MIGRATOR.run(&db).await.unwrap();
        db
    }

    fn defs() -> Vec<SettingDef> {
        declared(
            &json!({ "settings": [
                { "key": "every", "title": "Every", "type": "number", "default": 30, "max": 60 },
                { "key": "token", "title": "Token", "type": "secret", "required": true },
            ]})
            .to_string(),
        )
    }

    fn values(v: Value) -> Map<String, Value> {
        v.as_object().unwrap().clone()
    }

    #[tokio::test]
    async fn all_is_kept_or_nothing_and_only_changes_are_told() {
        let (db, sealer) = (db().await, Sealer::temporary());
        let save = async |v: Value| save(&db, &sealer, APP, &defs(), values(v)).await;

        let refused = match save(json!({ "every": 90, "token": null, "other": 1 })).await {
            Err(SaveError::Refused(r)) => r,
            other => panic!("{other:?}"),
        };
        assert_eq!(
            refused,
            BTreeMap::from([
                ("every".into(), Some(SettingError::OutOfRange)),
                ("token".into(), Some(SettingError::Required)),
                ("other".into(), None),
            ])
        );
        assert!(form(&db, APP, defs()).await.unwrap().iter().all(|f| !f.set));

        assert_eq!(save(json!({ "every": 45, "token": "s3cret" })).await.unwrap(), ["every", "token"]);
        // Null keeps a secret, and what is as it was is no change.
        assert_eq!(save(json!({ "every": 45, "token": null })).await.unwrap(), Vec::<String>::new());
        let sealed: String = sqlx::query_scalar("SELECT secret FROM desk_app_secret").fetch_one(&db).await.unwrap();
        assert!(!sealed.contains("s3cret"));

        let form = form(&db, APP, defs()).await.unwrap();
        assert_eq!((form[0].value.clone(), form[0].set), (Some(SettingValue::Number(45.0)), true));
        assert_eq!((form[1].value.clone(), form[1].set), (None, true));
        assert!(!serde_json::to_string(&form).unwrap().contains("s3cret"));

        assert_eq!(save(json!({ "every": null })).await.unwrap(), ["every"]);
        let left: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM desk_app_setting").fetch_one(&db).await.unwrap();
        assert_eq!(left, 0);
        forget(&mut db.acquire().await.unwrap(), APP).await.unwrap();
        let left: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM desk_app_secret").fetch_one(&db).await.unwrap();
        assert_eq!(left, 0);
    }

    #[test]
    fn a_manifest_without_settings_declares_none() {
        assert_eq!(declared("{}"), []);
        assert_eq!(declared("not json"), []);
        assert_eq!(defs().iter().map(|d| d.key.as_str()).collect::<Vec<_>>(), ["every", "token"]);
    }
}
