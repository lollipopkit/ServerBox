//! A handler runs to its end, whatever becomes of the request.
//!
//! Over HTTP/2 (what a browser speaks to an agent with TLS) ntex drops the
//! handler of a stream that was reset or whose connection closed, as when the
//! page is closed; over HTTP/1 it does not. Dropped between two of its steps,
//! a change stays half made: a new password whose old sessions go on, a backup
//! restored without its settings, a command killed midway, a session left open
//! on a host that allows few.
//!
//! So over HTTP/2 a request is served on a task of its own, and a client that
//! goes away loses the answer only. What the answer streams ends with it, and
//! a body still being sent ends in an error, as over HTTP/1.

use ntex::http::{Method, StatusCode, Version};
use ntex::service::{BindCtx, Ctx, Middleware, Pipeline, Service};
use ntex::web::error::InternalError;
use ntex::web::{State, WebError, WebRequest, WebResponse};

pub struct ToTheEnd;

impl<S, St> Middleware<S, St> for ToTheEnd
where
    S: Service<St, WebRequest, Res = WebResponse, Error = WebError<St, St::Error>> + 'static,
    St: State + Clone,
{
    type Service = ToTheEndService<St>;

    fn create(&self, st: &St, service: S) -> Self::Service {
        ToTheEndService { service: Pipeline::new(st.clone(), service) }
    }
}

pub struct ToTheEndService<St: State> {
    /// A pipeline, because a task needs a call that borrows nothing.
    service: Pipeline<WebRequest, WebResponse, WebError<St, St::Error>>,
}

impl<St: State> Service<St, WebRequest> for ToTheEndService<St> {
    type Res = WebResponse;
    type Error = WebError<St, St::Error>;

    fn bind(&self, ctx: BindCtx<'_>) {
        self.service.bind_to(&ctx);
    }

    async fn ready(&self, _: Ctx<'_, Self, St>) -> Result<(), Self::Error> {
        self.service.ready().await
    }

    async fn shutdown(&self, _: Ctx<'_, Self, St>) {
        self.service.shutdown().await;
    }

    async fn call(&self, req: WebRequest, _: Ctx<'_, Self, St>) -> Result<WebResponse, Self::Error> {
        // Long-polling `GET /api/v1/operations/...` is read-only and should
        // cancel when the client disconnects rather than holding a task for 100s.
        if req.version() != Version::HTTP_2
            || (req.method() == Method::GET && req.path().starts_with("/api/v1/operations/"))
        {
            return self.service.call(req).await;
        }
        ntex::rt::spawn(self.service.call_static(req)).await.unwrap_or_else(|e| {
            tracing::error!("a request did not end: {e:?}");
            Err(WebError::from_err(InternalError::new("internal", StatusCode::INTERNAL_SERVER_ERROR)))
        })
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::Duration;

    use futures::StreamExt;
    use ntex::web::{self, App, HttpResponse, test};

    use super::ToTheEnd;

    /// Begun and ended calls of one route.
    #[derive(Default)]
    struct Seen(AtomicUsize, AtomicUsize);

    static WRAPPED: Seen = Seen(AtomicUsize::new(0), AtomicUsize::new(0));
    static BARE: Seen = Seen(AtomicUsize::new(0), AtomicUsize::new(0));
    static BODY: Seen = Seen(AtomicUsize::new(0), AtomicUsize::new(0));

    impl Seen {
        async fn step(&self) -> HttpResponse {
            self.0.fetch_add(1, Ordering::Relaxed);
            tokio::time::sleep(Duration::from_millis(300)).await;
            self.1.fetch_add(1, Ordering::Relaxed);
            HttpResponse::NoContent().build()
        }

        async fn begun(&self) {
            reached(&self.0, 1).await;
        }

        async fn ended(&self) -> bool {
            tokio::time::timeout(Duration::from_secs(2), reached(&self.1, 1)).await.is_ok()
        }
    }

    async fn reached(n: &AtomicUsize, at: usize) {
        while n.load(Ordering::Relaxed) < at {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    }

    #[ntex::test]
    async fn a_handler_goes_on_when_its_client_goes_away() {
        let srv = test::server_with(test::config().h2(), async |_| {
            App::new()
                .service(
                    web::scope("/api")
                        .middleware(ToTheEnd)
                        .route("/change", web::post().to(async || WRAPPED.step().await))
                        .route(
                            "/body",
                            web::post().to(async |mut body: web::types::Payload| {
                                BODY.0.fetch_add(1, Ordering::Relaxed);
                                while let Some(Ok(_)) = body.next().await {}
                                BODY.1.fetch_add(1, Ordering::Relaxed);
                                HttpResponse::NoContent().build()
                            }),
                        ),
                )
                .route("/bare", web::post().to(async || BARE.step().await))
        });
        let client = reqwest::Client::builder().no_proxy().http2_prior_knowledge().build().unwrap();
        let leave = async |path: &str, body: reqwest::Body, seen: &'static Seen| {
            tokio::select! {
                answer = client.post(srv.url(path)).body(body).send() => panic!("{path}: {answer:?}"),
                () = seen.begun() => {}
            }
        };

        leave("/api/change", "x".into(), &WRAPPED).await;
        assert!(WRAPPED.ended().await);
        // Without it ntex drops the handler, which is what this is for.
        leave("/bare", "x".into(), &BARE).await;
        assert!(!BARE.ended().await);

        // One that is reading a body never sent to its end does not wait on.
        let endless = futures::stream::once(async { Ok::<_, std::io::Error>("begun") }).chain(futures::stream::pending());
        leave("/api/body", reqwest::Body::wrap_stream(endless), &BODY).await;
        assert!(BODY.ended().await);

        let answered = client.post(srv.url("/api/change")).body("x").send().await.unwrap();
        assert_eq!((answered.version(), answered.status().as_u16()), (reqwest::Version::HTTP_2, 204));
    }
}
