//! Access-logging middleware that redacts credential-bearing URL segments and
//! omits query strings and sensitive headers (`Referer`, `Authorization`, `Cookie`).
//!
//! Replaces `ntex::web::middleware::Logger::default()`, which logs `%r` (full
//! request line including `?code=...&state=...` OAuth callbacks and `/ui/<ticket>/...`
//! desk-app UI tickets) and `%{Referer}i`.

use std::borrow::Cow;
use std::time::Instant;

use ntex::service::{Ctx, Middleware, Service};
use ntex::web::{WebRequest, WebResponse};

pub struct RedactedAccessLog;

/// Redacts sensitive path segments (currently `/api/v1/apps/<id>/ui/<ticket>/...`
/// and `/apps/<id>/ui/<ticket>/...`, including redundant slashes) and never
/// includes any query string.
pub fn redact_log_path(path: &str) -> Cow<'_, str> {
    let path = path.split('?').next().unwrap_or(path);
    let segments: Vec<&str> = path.split('/').filter(|s| !s.is_empty()).collect();
    let ui_ticket_idx = match segments.as_slice() {
        ["api", "v1", "apps", app_id, "ui", _, ..] if !app_id.is_empty() => Some(5),
        ["apps", app_id, "ui", _, ..] if !app_id.is_empty() => Some(3),
        _ => None,
    };
    let Some(idx) = ui_ticket_idx else {
        return Cow::Borrowed(path);
    };
    let mut redacted = String::with_capacity(path.len());
    for (i, seg) in segments.iter().enumerate() {
        redacted.push('/');
        if i == idx {
            redacted.push_str("<redacted>");
        } else {
            redacted.push_str(seg);
        }
    }
    Cow::Owned(redacted)
}

impl<S, St> Middleware<S, St> for RedactedAccessLog {
    type Service = RedactedAccessLogService<S>;

    fn create(&self, _: &St, service: S) -> Self::Service {
        RedactedAccessLogService { service }
    }
}

pub struct RedactedAccessLogService<S> {
    service: S,
}

impl<S, St, In> Service<St, WebRequest<In>> for RedactedAccessLogService<S>
where
    S: Service<St, WebRequest<In>, Res = WebResponse>,
{
    type Res = WebResponse;
    type Error = S::Error;

    ntex::forward_bind!(St, service);
    ntex::forward_ready!(St, service);
    ntex::forward_shutdown!(St, service);

    async fn call(
        &self,
        req: WebRequest<In>,
        ctx: Ctx<'_, Self, St>,
    ) -> Result<WebResponse, Self::Error> {
        let started = Instant::now();
        let method = req.method().clone();
        let redacted_path = redact_log_path(req.path()).into_owned();
        let res = ctx.call(&self.service, req).await;
        let elapsed_ms = started.elapsed().as_millis();
        match &res {
            Ok(resp) => {
                tracing::info!(
                    method = %method,
                    path = %redacted_path,
                    status = resp.status().as_u16(),
                    elapsed_ms,
                    "http"
                );
            }
            Err(_) => {
                tracing::info!(
                    method = %method,
                    path = %redacted_path,
                    elapsed_ms,
                    "http_err"
                );
            }
        }
        res
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn redacts_desk_app_ui_tickets_and_strips_query_strings() {
        assert_eq!(
            redact_log_path("/api/v1/apps/serverbox.cleanup/ui/secret-ticket-123/index.html"),
            "/api/v1/apps/serverbox.cleanup/ui/<redacted>/index.html"
        );
        assert_eq!(
            redact_log_path("/api/v1/apps/serverbox.cleanup/ui/secret-ticket-123"),
            "/api/v1/apps/serverbox.cleanup/ui/<redacted>"
        );
        assert_eq!(
            redact_log_path("//api/v1/apps/serverbox.cleanup//ui/secret-ticket-123/app.js"),
            "/api/v1/apps/serverbox.cleanup/ui/<redacted>/app.js"
        );
        assert_eq!(
            redact_log_path("/apps/serverbox.cleanup/ui/secret-ticket-123/index.html"),
            "/apps/serverbox.cleanup/ui/<redacted>/index.html"
        );
        assert_eq!(
            redact_log_path("/api/v1/agent/mcp/oauth/callback?code=secret_oauth&state=xyz"),
            "/api/v1/agent/mcp/oauth/callback"
        );
        assert_eq!(redact_log_path("/api/v1/health"), "/api/v1/health");
        assert_eq!(
            redact_log_path("/api/v1/apps/serverbox.cleanup/launch"),
            "/api/v1/apps/serverbox.cleanup/launch"
        );
    }
}
