//! Lists the agent keeps whole: read whole, and saved whole.
//!
//! What a client saves is the list it read, with its change made in it. One
//! read an hour ago in another browser has what was saved since missing, and
//! saving it would remove that. So a `GET` says which list it answered, as
//! `revision`, and a `PUT` that names one (`?revision=`) is refused with 409
//! `changed_elsewhere` once the list is another. A `PUT` that names none is
//! taken as it always was: the app, and panels from before this, send none.

use ntex::http::StatusCode;
use ntex::web::{HttpRequest, HttpResponse, types::Query};
use serde::{Deserialize, Serialize};
use serde_json::Value;

pub const CHANGED_ELSEWHERE: &str = "changed_elsewhere";

#[derive(Deserialize)]
struct Named {
    #[serde(default)]
    revision: Option<String>,
}

/// Held from the check to the write, so that of two writes made from one
/// revision the second is refused. One for every list: they are saved by hand.
static TURN: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

pub async fn turn() -> tokio::sync::MutexGuard<'static, ()> {
    TURN.lock().await
}

/// Names [list] as it is shown to a client. A secret is in no list that is
/// shown, so one that changed alone is not seen here; nor is it lost, since a
/// client that was not told it sends none and the stored one is kept.
fn of(list: &impl Serialize) -> String {
    // Through `Value`, which orders a map's keys.
    let text = serde_json::to_value(list).unwrap_or(Value::Null).to_string();
    blake3::hash(text.as_bytes()).to_hex()[..32].to_string()
}

/// 200 with [view], an object, and the revision of [list] in it.
pub fn answer(view: &impl Serialize, list: &impl Serialize) -> HttpResponse {
    let mut view = serde_json::to_value(view).unwrap_or(Value::Null);
    if let Value::Object(fields) = &mut view {
        fields.insert("revision".to_string(), Value::String(of(list)));
    }
    HttpResponse::Ok().json(&view)
}

/// The refusal of a write made from another list than [now], the stored one,
/// or a `400` if the query string itself is malformed (so a broken `?revision=`
/// never silently bypasses optimistic concurrency checks).
pub fn moved(req: &HttpRequest, now: &impl Serialize) -> Option<HttpResponse> {
    if req.query_string().is_empty() {
        return None;
    }
    let named = match Query::<Named>::from_query(req.query_string()) {
        Ok(q) => q.into_inner().revision?,
        Err(_) => return Some(super::respond::error(StatusCode::BAD_REQUEST, "invalid_query")),
    };
    (named != of(now)).then(|| super::respond::error(StatusCode::CONFLICT, CHANGED_ELSEWHERE))
}
