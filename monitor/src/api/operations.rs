//! The answer of a change that takes longer than a connection waits.
//!
//! A disk is copied in one `virsh` call, which takes a disk's time. A proxy in
//! front of the agent gives an answer a minute or two, and a browser not much
//! more. So a client says how long it waits (`?wait=50`, in seconds): a change
//! still running then is answered `202 {"operation": id}` and goes on, and
//! `GET /operations/{id}?wait=50` answers the same way until it has ended, then
//! as the change itself would have. A client that says nothing waits for as
//! long as it takes.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use ntex::http::StatusCode;
use ntex::http::body::{Body, ResponseBody};
use ntex::util::Bytes;
use ntex::web::{self, HttpRequest, HttpResponse};
use serde::Deserialize;
use tokio::sync::watch;

use super::WebError;
use super::authz;
use super::server::AppState;
use crate::agent_mode::uuid_v4;
use crate::utils::lock::LockExt;

/// The longest a client may have one request held.
const MAX_WAIT: u64 = 100;

/// How long an answer nobody came for is kept.
const KEPT_FOR: Duration = Duration::from_secs(600);

/// Cap on tracked background operations so unbounded polling cannot exhaust memory.
const MAX_OPERATIONS: usize = 256;

/// An answer: its status, and its JSON.
#[derive(Clone)]
struct Answer(StatusCode, Bytes);

impl Answer {
    fn of(mut response: HttpResponse) -> Self {
        let body = match response.take_body() {
            ResponseBody::Body(Body::Bytes(bytes)) | ResponseBody::Other(Body::Bytes(bytes)) => bytes,
            _ => Bytes::new(),
        };
        Self(response.status(), body)
    }

    fn response(&self) -> HttpResponse {
        HttpResponse::builder(self.0).content_type("application/json").body(self.1.clone())
    }
}

struct Slot {
    created: Instant,
    answer: watch::Receiver<Option<Answer>>,
}

/// The changes still running for a client that was told so, and those ended
/// since, by id.
#[derive(Default)]
pub struct Operations(Mutex<HashMap<String, Slot>>);

#[derive(Deserialize)]
pub struct Wait {
    /// Seconds.
    wait: Option<u64>,
}

impl Wait {
    fn time(&self) -> Option<Duration> {
        self.wait.map(|s| Duration::from_secs(s.clamp(1, MAX_WAIT)))
    }
}

fn running(id: &str) -> HttpResponse {
    HttpResponse::Accepted().json(&serde_json::json!({ "operation": id }))
}

struct SlotGuard {
    operations: Arc<Operations>,
    id: String,
    active: bool,
}

impl SlotGuard {
    fn disarm(&mut self) {
        self.active = false;
    }
}

impl Drop for SlotGuard {
    fn drop(&mut self) {
        if self.active {
            self.operations.0.locked().remove(&self.id);
        }
    }
}

/// `handler`, answered as the module says.
pub(crate) fn polled<B: 'static>(
    handler: impl AsyncFn(HttpRequest, B, Arc<AppState>) -> Result<HttpResponse, WebError> + Clone + 'static,
) -> impl AsyncFn(HttpRequest, web::types::Query<Wait>, B, Arc<AppState>) -> Result<HttpResponse, WebError> + 'static {
    async move |req, wait, body, state| {
        let Some(wait) = wait.time() else {
            return handler(req, body, state).await;
        };
        let (handler, operations) = (handler.clone(), state.operations.clone());
        let id = uuid_v4();
        let (done, answer) = watch::channel(None);
        // Reserve a slot before spawning `handler` so a 503 never triggers an
        // untracked background mutation.
        {
            let mut map = operations.0.locked();
            if map.len() >= MAX_OPERATIONS {
                let oldest_done = map
                    .iter()
                    .filter(|(_, s)| s.answer.borrow().is_some())
                    .min_by_key(|(_, s)| s.created)
                    .map(|(k, _)| k.clone());
                if let Some(k) = oldest_done {
                    map.remove(&k);
                } else {
                    return Ok(authz::error(
                        StatusCode::SERVICE_UNAVAILABLE,
                        "too_many_operations",
                        "Too many background operations are already running; try again shortly.",
                    ));
                }
            }
            map.insert(id.clone(), Slot { created: Instant::now(), answer });
        }
        let mut guard = SlotGuard { operations: operations.clone(), id: id.clone(), active: true };
        let mut change = ntex::rt::spawn(async move { handler(req, body, state).await });
        let ended = |answer: Result<Result<HttpResponse, WebError>, _>| match answer {
            Ok(Ok(response)) => response,
            Ok(Err(_)) | Err(_) => HttpResponse::InternalServerError().build(),
        };
        if let Ok(answer) = tokio::time::timeout(wait, &mut change).await {
            // Finished within `wait`: SlotGuard removes the reserved entry on drop.
            return Ok(ended(answer));
        }
        // Hand ownership of the slot cleanup over to the detached watcher.
        guard.disarm();
        let told = running(&id);
        let cleanup_guard = SlotGuard { operations: operations.clone(), id: id.clone(), active: true };
        ntex::rt::spawn_detached(async move {
            let _cleanup = cleanup_guard;
            done.send_replace(Some(Answer::of(ended(change.await))));
            tokio::time::sleep(KEPT_FOR).await;
        });
        Ok(told)
    }
}

pub async fn get(
    req: HttpRequest,
    id: web::types::Path<String>,
    wait: web::types::Query<Wait>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    if let Err(refused) = authz::acting_caller(&req, &state).await {
        return Ok(refused);
    }
    let found = state.operations.0.locked().get(id.as_str()).map(|s| s.answer.clone());
    let Some(mut answer) = found else {
        return Ok(authz::error(
            StatusCode::NOT_FOUND,
            "unknown_operation",
            "The agent restarted while this was running. Look at the host for how it ended.",
        ));
    };
    let ended = tokio::time::timeout(wait.time().unwrap_or(Duration::from_secs(1)), answer.wait_for(Option::is_some)).await;
    Ok(match ended {
        Ok(Ok(answer)) => answer.as_ref().map_or_else(|| running(&id), Answer::response),
        // Sender dropped without producing a response: remove the dead slot and
        // fail explicitly instead of returning 202 forever.
        Ok(Err(_)) => {
            state.operations.0.locked().remove(id.as_str());
            authz::error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "operation_failed",
                "The background operation ended without an answer.",
            )
        }
        Err(_) => running(&id),
    })
}
